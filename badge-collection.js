(function () {
  'use strict';

  var BADGES = [{
    key: 'credo_santa',
    title: 'クレドサンタ',
    subtitle: 'CHRISTMAS LIMITED',
    image: './credo-santa-badge.webp',
    meaning: '何度も参加してクレドに親しんだ人が、今度は行動で周りに届ける。',
    condition: '2026年12月24日時点で、クエスト参加4回以上の方へのクリスマス限定称号です。'
  }];

  var styleText = [
    '.badge-collection{margin:14px 0;padding:16px;border:1px solid #CFE3ED;border-radius:18px;background:linear-gradient(180deg,#fff 0%,#F7FCFE 100%);box-shadow:0 4px 12px rgba(31,105,131,.06)}',
    '.badge-collection-head{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:5px}',
    '.badge-collection-kicker{font-size:9px;font-weight:900;letter-spacing:.16em;color:#A97820}',
    '.badge-collection-title{margin:3px 0 0;font-size:18px;font-weight:900;color:#173244}',
    '.badge-collection-count{flex:none;border-radius:999px;background:#FFF4D5;border:1px solid #E9D39A;color:#86631B;padding:6px 10px;font-size:11px;font-weight:900}',
    '.badge-collection-lead{margin:7px 0 13px;color:#6B8090;font-size:11px;line-height:1.6}',
    '.badge-collection-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(112px,1fr));gap:9px}',
    '.badge-collection-item{min-width:0;padding:10px 8px 11px;border:1px solid #D7E8EF;border-radius:14px;background:#fff;text-align:center}',
    '.badge-collection-item.is-earned{border-color:#E6CF8D;background:linear-gradient(180deg,#FFFCF3,#fff)}',
    '.badge-collection-visual{position:relative;width:100%;max-width:112px;margin:0 auto 6px;aspect-ratio:1/1;display:grid;place-items:center}',
    '.badge-collection-visual img{display:block;width:100%;height:100%;object-fit:contain}',
    '.badge-collection-item.is-locked .badge-collection-visual img{filter:grayscale(1);opacity:.38}',
    '.badge-collection-lock{position:absolute;inset:0;display:grid;place-items:center;color:#55717F;font-size:23px;text-shadow:0 1px 4px #fff}',
    '.badge-collection-name{font-size:12px;font-weight:900;color:#173244;line-height:1.4;overflow-wrap:anywhere}',
    '.badge-collection-subtitle{margin-top:2px;font-size:8px;font-weight:900;letter-spacing:.08em;color:#A97820}',
    '.badge-collection-status{display:inline-block;margin-top:6px;padding:4px 8px;border-radius:999px;background:#EEF4F6;color:#657D88;font-size:9px;font-weight:900}',
    '.badge-collection-item.is-earned .badge-collection-status{background:#FFF0C8;color:#805C0B}',
    '.badge-collection-date{margin-top:5px;color:#8497A0;font-size:9px}',
    '.badge-collection-meaning{margin:12px 0 0;padding:10px 11px;border-radius:12px;background:#F4F9FB;color:#4F6D7B;font-size:10px;line-height:1.65;text-align:left}',
    '.badge-collection-error{color:#A43E36;font-size:11px;line-height:1.6;padding:8px 0}',
    '.badge-collection-retry{margin-top:7px;border:1px solid #B8D8E5;border-radius:9px;padding:7px 11px;background:#fff;color:#176D91;font-size:10px;font-weight:900;cursor:pointer}'
  ].join('');

  function byId(id) { return document.getElementById(id); }
  function make(tag, className, value) {
    var node = document.createElement(tag);
    if (className) node.className = className;
    if (value != null) node.textContent = String(value);
    return node;
  }
  function formatDate(value) {
    if (!value) return '';
    var date = new Date(value);
    if (Number.isNaN(date.getTime())) return '';
    return new Intl.DateTimeFormat('ja-JP', {
      year: 'numeric', month: '2-digit', day: '2-digit'
    }).format(date);
  }

  function ensureCollectionSection() {
    var existing = byId('badgeCollectionSection');
    if (existing) return existing;
    var section = make('section', 'badge-collection');
    section.id = 'badgeCollectionSection';
    section.setAttribute('aria-label', '称号コレクション');

    var head = make('div', 'badge-collection-head');
    var titleWrap = make('div');
    titleWrap.appendChild(make('div', 'badge-collection-kicker', 'TITLE COLLECTION'));
    titleWrap.appendChild(make('h3', 'badge-collection-title', '称号コレクション'));
    head.appendChild(titleWrap);
    head.appendChild(make('div', 'badge-collection-count', '0 / ' + BADGES.length));
    head.lastChild.id = 'badgeCollectionCount';
    section.appendChild(head);
    section.appendChild(make('p', 'badge-collection-lead', 'クレドクエストで獲得した特別な称号を集めよう。'));

    var grid = make('div', 'badge-collection-grid');
    grid.id = 'badgeCollectionGrid';
    section.appendChild(grid);

    var meaning = make('p', 'badge-collection-meaning',
      '称号は、参加や行動の積み重ねを記録するコレクションです。');
    meaning.id = 'badgeCollectionMeaning';
    section.appendChild(meaning);

    var anchor = byId('profileIconStatus') || document.querySelector('#mypage .profile-icon-card');
    if (anchor && anchor.parentNode) anchor.parentNode.insertBefore(section, anchor.nextSibling);
    return section;
  }

  function renderCollection(earnedMap, isGuest) {
    var section = ensureCollectionSection();
    var grid = byId('badgeCollectionGrid');
    var count = byId('badgeCollectionCount');
    var meaning = byId('badgeCollectionMeaning');
    if (!grid) return;
    grid.replaceChildren();

    var earnedCount = BADGES.filter(function (badge) { return !!earnedMap[badge.key]; }).length;
    if (count) count.textContent = earnedCount + ' / ' + BADGES.length + ' 獲得';

    BADGES.forEach(function (badge) {
      var earned = !!earnedMap[badge.key];
      var card = make('article', 'badge-collection-item ' + (earned ? 'is-earned' : 'is-locked'));
      var visual = make('div', 'badge-collection-visual');
      var image = document.createElement('img');
      image.src = badge.image;
      image.alt = badge.title + ' バッジ';
      image.loading = 'lazy';
      image.onerror = function () {
        image.style.display = 'none';
        visual.appendChild(make('span', 'badge-collection-lock', '🎁'));
      };
      visual.appendChild(image);
      if (!earned) visual.appendChild(make('span', 'badge-collection-lock', '🔒'));
      card.appendChild(visual);

      card.appendChild(make('div', 'badge-collection-name', badge.title));
      card.appendChild(make('div', 'badge-collection-subtitle', badge.subtitle));
      card.appendChild(make('div', 'badge-collection-status', earned ? '獲得済み' : (isGuest ? 'ログインして確認' : '未獲得')));

      if (earned) {
        var awardedAt = earnedMap[badge.key].awarded_at;
        var date = formatDate(awardedAt);
        if (date) card.appendChild(make('div', 'badge-collection-date', date + ' 獲得'));
      } else if (!isGuest) {
        card.appendChild(make('div', 'badge-collection-date', '12/24時点・参加4回以上'));
      }
      grid.appendChild(card);
    });

    if (meaning) {
      meaning.textContent = BADGES.map(function (badge) {
        return badge.title + '：' + badge.meaning;
      }).join(' ');
      if (isGuest) meaning.textContent += ' ログインすると、自分の獲得状況を確認できます。';
    }
  }

  function renderError() {
    var section = ensureCollectionSection();
    var grid = byId('badgeCollectionGrid');
    if (!grid) return;
    grid.replaceChildren();
    var error = make('div', 'badge-collection-error',
      '称号を読み込めませんでした。通信状態を確認して、もう一度お試しください。');
    var retry = make('button', 'badge-collection-retry', '再読み込み');
    retry.type = 'button';
    retry.addEventListener('click', loadBadgeCollection);
    error.appendChild(document.createElement('br'));
    error.appendChild(retry);
    grid.appendChild(error);
  }

  var loading = false;
  var lastLoadedUserId = '';
  async function loadBadgeCollection() {
    if (loading) return;
    loading = true;
    try {
      ensureCollectionSection();
      var grid = byId('badgeCollectionGrid');
      if (grid) {
        grid.replaceChildren(make('div', 'badge-collection-date', '称号を読み込んでいます…'));
      }

      if (typeof supabaseClient === 'undefined' || !supabaseClient || !supabaseClient.auth) {
        throw new Error('Supabase client unavailable');
      }
      var userResult = await supabaseClient.auth.getUser();
      if (userResult.error) throw userResult.error;
      var user = userResult.data && userResult.data.user;
      if (!user) {
        lastLoadedUserId = '';
        renderCollection({}, true);
        return;
      }

      var result = await supabaseClient
        .from('kredo_user_badges')
        .select('badge_key, awarded_at')
        .eq('user_id', user.id);
      if (result.error) throw result.error;

      var earnedMap = {};
      (Array.isArray(result.data) ? result.data : []).forEach(function (row) {
        earnedMap[row.badge_key] = row;
      });
      lastLoadedUserId = user.id;
      renderCollection(earnedMap, false);
    } catch (error) {
      console.warn('Badge collection could not be loaded:', error);
      renderError();
    } finally {
      loading = false;
    }
  }

  function init() {
    var style = document.createElement('style');
    style.id = 'badgeCollectionStyles';
    style.textContent = styleText;
    document.head.appendChild(style);
    ensureCollectionSection();
    window.loadBadgeCollection = loadBadgeCollection;

    var originalShow = window.show;
    if (typeof originalShow === 'function' && !originalShow.__badgeCollectionWrapped) {
      var wrappedShow = function (id) {
        var result = originalShow.apply(this, arguments);
        if (id === 'mypage') loadBadgeCollection();
        return result;
      };
      wrappedShow.__badgeCollectionWrapped = true;
      window.show = wrappedShow;
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init, { once: true });
  } else {
    init();
  }
})();