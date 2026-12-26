// Browser-only Supabase test double. All state remains in this disposable browser context.
(() => {
  const today = '2026-12-26';
  const calls = [];
  let authListener = null;
  const resultChain = (data = []) => {
    const chain = {};
    for (const method of ['select','order','eq','neq','limit','in','gte','lte','is','not','filter','match','insert','update','upsert','delete']) {
      chain[method] = () => chain;
    }
    chain.maybeSingle = async () => ({ data: null, error: null });
    chain.single = async () => ({ data: null, error: null });
    chain.then = (resolve, reject) => Promise.resolve({ data, error: null }).then(resolve, reject);
    return chain;
  };
  window.__mockSupabaseCalls = calls;
  window.supabase = {
    createClient: () => ({
      auth: {
        onAuthStateChange(callback) {
          authListener = callback;
          queueMicrotask(() => callback('INITIAL_SESSION', null));
          return { data: { subscription: { unsubscribe() {} } } };
        },
        async getSession() {
          if (authListener) queueMicrotask(() => authListener('INITIAL_SESSION', null));
          return { data: { session: null }, error: null };
        },
        async getUser() { return { data: { user: null }, error: null }; },
        async signOut() { return { error: null }; }
      },
      from(table) {
        calls.push({ type: 'from', table });
        return resultChain([]);
      },
      async rpc(name, args = {}) {
        calls.push({ type: 'rpc', name, args });
        if (name === 'kredo_get_daily_quest_question_indices') {
          return { data: { quest_date: today, question_indices: [14, 13, 10, 2, 7] }, error: null };
        }
        if (name === 'kredo_get_point_bonus_info') {
          return { data: { is_bonus_day: false, is_makeup_day: false, bonus_multiplier: 1 }, error: null };
        }
        return { data: null, error: null };
      },
      storage: {
        from() {
          return {
            async upload() { return { data: null, error: null }; },
            async remove() { return { data: null, error: null }; },
            getPublicUrl(path) { return { data: { publicUrl: 'https://example.invalid/' + path } }; }
          };
        }
      }
    })
  };
})();
