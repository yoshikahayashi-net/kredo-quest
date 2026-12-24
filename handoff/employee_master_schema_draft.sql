-- 社員情報管理センター 基盤DDL案
-- 状態: 設計案のみ。本番・開発DBには未適用。
-- 適用前に管理者、RLS、Edge Function、Data API設定をレビューすること。

create schema if not exists private;

-- 社員情報はブラウザの anon / authenticated から直接アクセスさせない。
revoke all on schema private from public, anon, authenticated;
grant usage on schema private to service_role;

create table if not exists private.employees (
  employee_no text primary key
    check (employee_no = btrim(employee_no)
       and length(employee_no) between 1 and 32),
  full_name text not null
    check (full_name = btrim(full_name)
       and length(full_name) between 1 and 120),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table private.employees is
  'Company employee master. employee_no is the immutable company-wide primary key.';
comment on column private.employees.employee_no is
  'Immutable employee number. Keep as text to preserve leading zeroes.';
comment on column private.employees.full_name is
  'Employee legal/full name. Never expose this table directly through the browser Data API.';

-- The company employee number is immutable once an employee record exists.
create or replace function private.reject_employee_no_change()
returns trigger
language plpgsql
set search_path = ''
as $
begin
  if new.employee_no is distinct from old.employee_no then
    raise exception 'employee_no is immutable and cannot be changed';
  end if;
  return new;
end;
$;

revoke all on function private.reject_employee_no_change() from public, anon, authenticated;
grant execute on function private.reject_employee_no_change() to service_role;

drop trigger if exists employees_employee_no_immutable on private.employees;
create trigger employees_employee_no_immutable
before update of employee_no on private.employees
for each row execute function private.reject_employee_no_change();

create table if not exists private.employee_master_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role text not null check (role in ('super_admin', 'employee_admin', 'link_approver')),
  created_at timestamptz not null default now(),
  created_by uuid references auth.users(id) on delete set null
);

comment on table private.employee_master_admins is
  'Separate authorization list for the employee master. Not interchangeable with kredo_admins.';

create table if not exists private.employee_account_links (
  employee_no text primary key
    references private.employees(employee_no) on update cascade on delete restrict,
  auth_user_id uuid not null unique
    references auth.users(id) on delete cascade,
  linked_at timestamptz not null default now(),
  linked_by uuid references auth.users(id) on delete set null,
  link_method text not null default 'admin_approval'
    check (link_method in ('admin_approval', 'verified_company_email', 'migration'))
);

comment on table private.employee_account_links is
  'One-to-one mapping between an employee number and an existing Supabase Auth user.';

create table if not exists private.employee_link_requests (
  id uuid primary key default gen_random_uuid(),
  employee_no text not null
    references private.employees(employee_no) on update cascade on delete restrict,
  auth_user_id uuid not null
    references auth.users(id) on delete cascade,
  status text not null default 'pending'
    check (status in ('pending', 'approved', 'rejected', 'cancelled')),
  requested_at timestamptz not null default now(),
  reviewed_at timestamptz,
  reviewed_by uuid references auth.users(id) on delete set null,
  review_note text
    check (review_note is null or length(review_note) <= 500)
);

create unique index if not exists employee_link_requests_one_pending_per_user
  on private.employee_link_requests(auth_user_id)
  where status = 'pending';

create unique index if not exists employee_link_requests_one_pending_per_employee
  on private.employee_link_requests(employee_no)
  where status = 'pending';

create index if not exists employee_link_requests_status_requested_at
  on private.employee_link_requests(status, requested_at desc);

comment on table private.employee_link_requests is
  'Self-service link requests. Approval must verify identity outside the submitted name/employee number alone.';

create table if not exists private.employee_import_batches (
  id uuid primary key default gen_random_uuid(),
  imported_by uuid not null references auth.users(id) on delete restrict,
  inserted_count integer not null default 0 check (inserted_count >= 0),
  updated_count integer not null default 0 check (updated_count >= 0),
  unchanged_count integer not null default 0 check (unchanged_count >= 0),
  rejected_count integer not null default 0 check (rejected_count >= 0),
  created_at timestamptz not null default now()
);

comment on table private.employee_import_batches is
  'Metadata only. The original employee roster file is not stored.';

create table if not exists private.employee_master_audit_logs (
  id bigint generated always as identity primary key,
  actor_user_id uuid references auth.users(id) on delete set null,
  action text not null
    check (action in ('import', 'employee_insert', 'employee_update', 'employee_deactivate',
                      'link_request', 'link_approve', 'link_reject', 'unlink')),
  employee_no text,
  target_auth_user_id uuid references auth.users(id) on delete set null,
  import_batch_id uuid references private.employee_import_batches(id) on delete set null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists employee_master_audit_logs_employee_no_created_at
  on private.employee_master_audit_logs(employee_no, created_at desc);

-- Defense in depth. These tables remain inaccessible to anon/authenticated.
alter table private.employees enable row level security;
alter table private.employee_master_admins enable row level security;
alter table private.employee_account_links enable row level security;
alter table private.employee_link_requests enable row level security;
alter table private.employee_import_batches enable row level security;
alter table private.employee_master_audit_logs enable row level security;

revoke all on table
  private.employees,
  private.employee_master_admins,
  private.employee_account_links,
  private.employee_link_requests,
  private.employee_import_batches,
  private.employee_master_audit_logs
from public, anon, authenticated;

grant all on table
  private.employees,
  private.employee_master_admins,
  private.employee_account_links,
  private.employee_link_requests,
  private.employee_import_batches,
  private.employee_master_audit_logs
to service_role;

grant usage, select on sequence private.employee_master_audit_logs_id_seq to service_role;

-- NOTE:
-- 1. Keep service_role credentials exclusively in trusted server-side Edge Functions.
-- 2. Edge Functions must validate the caller with Auth getUser(access_token), then
--    verify private.employee_master_admins before imports, updates, approvals or exports.
-- 3. Do not create a SECURITY DEFINER function in public for broad employee directory access.
-- 4. Search endpoint must enforce minimum query length, result limits, rate limits,
--    and return only the minimum candidate fields needed.
-- 5. Do not automatically deactivate employees missing from a later CSV upload.
-- 6. A pending self-link request must be approved by a verified employee master admin.
