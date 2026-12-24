# クレドサンタ称号コレクション 本番反映手順

## 反映するもの
- `badge-collection.js`（バッジ画像を内包しているため、このファイル単体で表示できます）
- 本番 `index.html` への script タグ1行追加

## 本番リポジトリへの反映
本番リポジトリ `hogetsu-kogyo/kredo-quest` のルートに `badge-collection.js` をアップロードします。

本番の `index.html` はこの開発ブランチのものに丸ごと置き換えず、既存の末尾スクリプト付近に次の1行だけ追加してください。

```html
<script src="./badge-collection.js?v=20261224-1" defer></script>
```

`redemption-tracker.js` の後、`quiz-submissions.js` の前に置いてください。

## 本番DB
本番Supabaseには以下を反映済みです。
- `public.kredo_user_badges` テーブル作成
- RLS有効化
- ログイン中の本人のみSELECT可能
- anon・authenticatedからのINSERT/UPDATE/DELETE権限なし
- 2026年12月24日時点でクエスト参加記録4回以上の18アカウントに `credo_santa` を付与済み

## 動作確認
1. 対象者アカウントでログインし、マイページを開く。
2. 「称号コレクション」にクレドサンタのバッジ・獲得日・意味が表示されることを確認。
3. 対象外アカウントでは未獲得表示になることを確認。
4. ログアウト後または別アカウントで、他人の獲得状況が表示されないことを確認。

この称号は2026年12月24日時点の参加履歴に基づくクリスマス限定配布です。今回の配布対象スナップショットに含まれないアカウントへ、後日自動付与は行いません。
