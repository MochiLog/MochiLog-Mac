# MochiLog Mac 1.0.8

## 日本語

・OSペアリング等の失敗時にコレクターの終了コードが正常終了（0）として返ってしまう不具合を修正し、エラーを正確に検知・表示できるようにしました。
・Watchログや旧形式のキュー配置を含む正当なキュー階層を受領完了処理で拒否してしまう不具合を修正し、転送キューの詰まりを解消しました。
・他端末の強制再送マーカーがクラウドログ共有（Shared::）転送に波及しないよう分離しました。
・診断ログの日別削除時のロック保護を強化し、並行書き込みとの競合を防止しました。
・内蔵コレクターの `pymobiledevice3` を 11.75.0 へ更新しました。

既存のペアリングと保存済みログを引き継ぎます。対応環境はmacOS 27以降です。

## English

• Fixed an issue where collector CLI failures (such as system pairing errors) exited with status code 0 instead of propagating non-zero exit codes.
• Fixed a queue deadlock where `archiveAcknowledged` rejected valid Watch, proxied Host, and flat queue paths.
• Scoped `.force-resend` markers strictly to each device's own queue so they never affect cloud-shared (`Shared::`) transfers to other devices.
• Protected daily diagnostic log deletion inside the archive lock to prevent concurrent append races.
• Updated bundled `pymobiledevice3` to 11.75.0.

Existing pairings and stored logs are preserved. Requires macOS 27 or later.
