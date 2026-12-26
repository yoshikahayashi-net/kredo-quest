const { chromium } = require('playwright');
const fs = require('node:fs');
const path = require('node:path');

(async () => {
  const browser = await chromium.launch({ headless: true });
  const page = await browser.newPage({ viewport: { width: 390, height: 844 }, deviceScaleFactor: 1, timezoneId: 'Asia/Tokyo' });
  const errors = [];
  const consoleErrors = [];
  page.on('pageerror', error => errors.push(error.message));
  page.on('console', message => { if (message.type() === 'error') consoleErrors.push(message.text()); });
  const mock = fs.readFileSync(path.join(__dirname, 'mock-supabase.js'), 'utf8');
  await page.route('**/@supabase/supabase-js@2*', route => route.fulfill({
    status: 200,
    contentType: 'application/javascript; charset=utf-8',
    body: mock
  }));

  try {
    await page.goto('http://127.0.0.1:4173/', { waitUntil: 'domcontentloaded' });
    await page.waitForFunction(() => {
      const button = document.getElementById('homeSecondaryCta');
      return button && !button.hidden && !document.getElementById('homePrimaryCta')?.disabled;
    }, null, { timeout: 15000 });

    const home = await page.locator('#home').evaluate(el => el.classList.contains('active'));
    if (!home) throw new Error('ホーム画面が初期表示されません');

    await page.locator('#homeSecondaryCta').click();
    try {
      await page.waitForFunction(() => document.getElementById('quiz')?.classList.contains('active'), null, { timeout: 10000 });
    } catch (error) {
      const state = await page.evaluate(() => ({
        activeScreens: [...document.querySelectorAll('.screen.active')].map(el => el.id),
        guestButton: {
          hidden: document.getElementById('homeSecondaryCta')?.hidden,
          disabled: document.getElementById('homeSecondaryCta')?.disabled,
          label: document.getElementById('homeSecondaryCta')?.innerText
        },
        statusTexts: [...document.querySelectorAll('[role="status"], .toast, .toast-message')].map(el => el.textContent).filter(Boolean),
        mockCalls: window.__mockSupabaseCalls || []
      }));
      throw new Error('クエスト画面への遷移に失敗: ' + JSON.stringify({ state, pageErrors: errors, consoleErrors, cause: error.message }));
    }

    for (let question = 1; question <= 5; question++) {
      await page.locator('.choice').first().waitFor({ state: 'visible', timeout: 5000 });
      if (await page.locator('#qCount').innerText() !== question + ' / 6') {
        throw new Error('問題カウントが不正です: ' + await page.locator('#qCount').innerText());
      }
      await page.locator('.choice').first().click();
      await page.waitForFunction(() => document.getElementById('feedback')?.classList.contains('show'), null, { timeout: 5000 });
      const title = await page.locator('#feedbackTitle').innerText();
      if (!title.includes('回答を受け付けました')) throw new Error('ゲスト回答の受付表示が不正です: ' + title);
      await page.locator('#nextBtn').click();
      if (question < 5) {
        await page.waitForFunction((expected) => document.getElementById('qCount')?.innerText === expected + ' / 6', question + 1, { timeout: 5000 });
      }
    }

    await page.waitForFunction(() => document.getElementById('boss')?.classList.contains('active'), null, { timeout: 5000 });
    await page.locator('.boss-option').first().click();
    await page.waitForFunction(() => {
      const result = document.getElementById('bossResult');
      return result && result.style.display !== 'none' && result.textContent.trim().length > 0;
    }, null, { timeout: 5000 });
    await page.locator('#bossClear').click();
    await page.waitForFunction(() => document.getElementById('result')?.classList.contains('active'), null, { timeout: 5000 });

    const resultText = await page.locator('#resultBreakdown').innerText();
    if (!resultText.includes('ゲスト体験')) throw new Error('ゲスト完了結果が表示されません: ' + resultText);

    await page.locator('#navHome').click();
    await page.waitForFunction(() => document.getElementById('home')?.classList.contains('active'), null, { timeout: 5000 });

    const rpcCalls = await page.evaluate(() => (window.__mockSupabaseCalls || []).filter(x => x.type === 'rpc').map(x => x.name));
    if (!rpcCalls.includes('kredo_get_daily_quest_question_indices')) throw new Error('日替わり問題RPCが呼ばれていません');
    if (errors.length) throw new Error('ブラウザJavaScriptエラー: ' + errors.join(' | '));

    process.stdout.write(JSON.stringify({
      result: 'PASS',
      browser: 'Chromium headless',
      viewport: '390x844',
      checked: [
        'ホーム初期表示とゲスト導線',
        '日替わり問題RPC呼び出し',
        '5問すべての回答・次へ遷移',
        'BOSS選択と結果表示',
        'ゲスト完了画面',
        'ホームへの復帰',
        'ページ実行時エラーなし'
      ]
    }, null, 2) + '\n');
  } finally {
    await browser.close();
  }
})().catch(error => {
  process.stderr.write((error && error.stack) || String(error) + '\n');
  process.exitCode = 1;
});
