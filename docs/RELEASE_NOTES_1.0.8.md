# MochiLog Mac 1.0.8

## 日本語

・OSペアリング等の失敗時にコレクターの終了コードが正常終了（0）として返ってしまう不具合を修正し、エラーを正確に検知・表示できるようにしました。
・Watchログや旧形式のキュー配置を含む正当なキュー階層を受領完了処理で拒否してしまう不具合を修正し、転送キューの詰まりを解消しました。
・他端末の強制再送マーカーがクラウドログ共有（Shared::）転送に波及しないよう分離しました。
・診断ログの日別削除時のロック保護を強化し、デバッグログ削除時にiPhone側同期ログもあわせて削除するようにしました。
・手動IP設定の消失防止、Tailscale経由の外出先ライブバッテリー取得優先順位の改善、スリープ復帰およびリスナー障害時の自動再起動対応を追加しました。
・Keychain鍵欠損時の全端末保存ロックアウト防止、クラウドログ共有ハッシュキャッシュの高効率化、定数時間HMAC検証およびペアリングUIのセッション管理を強化しました。
・内蔵コレクターの `pymobiledevice3` を 11.75.0 へ更新しました。

既存のペアリングと保存済みログを引き継ぎます。対応環境はmacOS 27以降です。

## English

• Fixed an issue where collector CLI failures (such as system pairing errors) exited with status code 0 instead of propagating non-zero exit codes.
• Fixed a queue deadlock where `archiveAcknowledged` rejected valid Watch, proxied Host, and flat queue paths.
• Scoped `.force-resend` markers strictly to each device's own queue so they never affect cloud-shared (`Shared::`) transfers to other devices.
• Protected daily diagnostic log deletion inside the archive lock and ensured deleting debug logs also removes synced iPhone diagnostic archives.
• Preserved manual device IP settings across server state updates, prioritized recent Tailscale peer routes for remote live battery queries, and added automatic listener recovery after failure or macOS sleep/wake.
• Prevented Keychain key loss on one entry from locking out all state saves, optimized cloud sharing digest caching, unified constant-time HMAC verification, and improved pairing session lifecycle management.
• Updated bundled `pymobiledevice3` to 11.75.0.

Existing pairings and stored logs are preserved. Requires macOS 27 or later.
