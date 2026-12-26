# ClawGate の改善策の検証（2026-12-26）

基準は a24f659。順位は着手順にのみ使用した。再現可能な効果、実際の見逃し、既存データの有無で採用を判断した。アプリ、設定、実録音、稼働中のセッションには変更を加えていない。

## 01・05　音声キューの試作と資源測定を実施

機能を処理順に棚卸しした。AudioHubTranscriptScanner が読み取り位置を管理し、AudioHubOutbox が重複を判定して永続化する。AudioHubRuntime.drain は読めない原本を飛ばし、OriginalTransport と TranscriptDelivery が送信を担当する。受領確認または欠落確定でキューから除去する。ネットワークや原本を使わず比較できる、連続して読めない項目の選択を対象にした。

実装は候補ごとに pending を呼ぶ。ensureCurrentState は毎回ディスクを読み直して全体のダイジェストを照合する。1 KiB × 64件の固定キューで全件を飛ばす場合、末尾確認を含め65回。試作は一度だけ読み、全IDと順序の一致を毎回検査する。

```sh
mkdir -p .build
swiftc -O ClawGate/Core/PersonalHub/AudioHubOutbox.swift tools/theo/main.swift -o .build/theo-bench
/usr/bin/time -l .build/theo-bench
```

|段階|経過 ms|CPU ms|その時点までの最大 RSS（bytes）|
|---|---:|---:|---:|
|新規オープン|13.64|4.38|6635520|
|64件登録|182.43|128.57|9043968|
|現行の選択（5回の中央値）|13.11|10.71|9322496|
|試作の選択（同上）|0.135|0.134|9322496|
|1秒待機|1001.44|0.019|9322496|
|解放と後片付け|1.73|0.87|9338880|

全プロセスの最大RSSは9371648 bytes。固定条件の選択だけで約97倍、差は約13 ms。送信中に別の書き込みが起きると試作は変更に気付く時刻が変わる。実運用への採用は見送る。アプリ全体の起動・終了測定は実施しない。実サービスの起動を伴い、今回の局所測定から全体の負荷は判断できない。

## 03・04　プロジェクト内の検索と入力待ち集計を実装

SessionSnapshot は現在状態を持ち、CCStatusBarClient は起動時にも待機イベントを生成する。これを過去の待機開始時刻には使えない。Git の全1087コミット中、UTC 2026-06-26 より前の470件を検索でき、本文に audio を含む4件を確認した。Git履歴からAIの発言者や待ち時間は推定しない。

```sh
python3 tools/theo/history.py search --before 2026-06-26 --term audio
python3 tools/theo/history.py waits
python3 -B -m unittest discover -s tools/theo
```

import は標準入力の匿名化済みJSONLを作業ツリー固有の Git 管理領域内の theo.sqlite に保存する。自動送信・期限削除はない。search は要約の部分一致と Git メッセージの検索結果をID・時刻中心で返す。以下は合成例。

```json
{"session":"s1","at":100,"state":"waiting_input","summary":"audio retry"}
{"session":"s1","at":110,"state":"running","summary":"resume"}
```

at はUTC epoch秒。連続同一状態をまとめ、running または stopped までを入力待ち秒数とする。disconnect、bootstrap、末尾未解決は incomplete に数え、秒数に加えない。再取込、逆順、再オープン、半年超検索、競合、切断をテストし、合成2セッションで10秒・未確定1件と0秒・未確定1件を確認。実履歴の入力は0件で実時間は不明。

共通側には、プロジェクト別の匿名ID、重複しない時刻（同秒内の複数遷移は現形式では拒否）、切断・復帰を含む状態遷移、秘匿情報を除いた会話要約の出力が必要。作業ツリー削除後も半年以上検索するには共通側でアクセス制御・削除要求に対応した原本保持と再出力が必要。推論待ち、ツール待ちには別途開始・終了イベントが要る。生の会話収集と共通設定変更は実施しない。

## 06　資料提示を同じ8問で比較

`swift tools/theo/context.swift` を macOS 27.3.1 のオンデバイス Foundation Models で実行。各条件は新規セッション、greedy、8個の真偽値。正答は docs/audio-hub-producer.md の Selected-original upload 節から NNNYNYYY。採点時だけ正答を参照した。

|資料|回答|正答|入力＋スキーマ＋回答のトークン数|合計|
|---|---|---:|---:|---:|
|全文|YNNYNYYY|7/8|5124＋81＋21|5226|
|手製要約|NNNYNYYY|8/8|179＋81＋21|281|
|見出し一覧＋該当節|YNNYNYYY|7/8|760＋81＋21|862|

モデルの tokenCount で各要素を個別計測。結合済み transcript は順に5224、279、860。全文と索引では上限4 MiBに対し8 MiBを許容した。全問合格は要約だけ。設問に合わせた要約と事前選択した節を使った1課題であり、要約作成・検索コストや未知の設問には一般化しない。

## 07　削除候補を特定、削除は実施しない

AudioHubOutbox.init の loaded.pending.allSatisfy 内で sourceRecordRef と revision の非空検査および externalID の再計算・一致検査が二重。後半の同じ3条件が削除候補。externalID は同じ引数の長さ付きバイト列から決まる。本文ハッシュと原本検査は残す。Package.swift の直接依存 swift-nio は5製品すべてに import 実績あり。lineEnabled と federationEnabled は main.swift の実行分岐、jevEnabled は JevWindowTagger 等が参照。legacyPrefixSHA256 は AudioHubTranscriptScannerTests のデバイス変更時の復旧に使われる。これらは削除対象外。

## 08・09　未完了案件とミューテーション

GitHub の open Issue は0件。PR #14 は02の再送・復旧テスト、#15 は音声差し替え・復旧時間の検出。両方とも未マージで対象ファイルの重複なし。投稿・クローズ・マージは実施しない。

AudioHubOutbox.swift のみを ClawGate ターゲット、AudioHubOutboxTests.swift を UnitTests とした隔離 SwiftPM パッケージで swift test を実行。各行を単独で変更し、元に戻してから次を試す。

|変更|既存5件|追加後6件|
|---|---|---|
|remove(at: index) を remove(at: 0) に変更|見逃し|再オープン後の実値 missing, later が期待 blocked, later と不一致|
|throw Error.payloadMismatch を throw Error.conflict に変更|conflict と payloadMismatch の不一致|同じ不一致|
|limit >= 0 を limit > 0 に変更|同値（0件の prefix は空）|通過|

同値を除き検出は1/2から2/2。無変更の本体で6件成功。先頭以外を破棄するケースの検証不足を修正した。本体での誤削除は観測していない。

## 10　3か月のCI分析を実施

GitHub Actions runs の created を UTC 2026-09-26 から 2026-12-26 取得時点までに限定。77実行から Whisper provisioning 3件を分離。CI 74件の最終結果は成功30、失敗38、中止6。各 attempt の jobs を取得し、再実行で開始・終了時刻と名前が前回と同じ3件を除き297ジョブ。

初回の作成から最初の開始まで中央値3秒、p95 12秒。開始から最終終了まで中央値163.5秒、p95 260秒（中止含む、p95 は昇順の切り上げ順位）。再実行込みの占有は macOS 138件13825秒、Ubuntu 159件5134秒。合計約316分、ジョブ別分切り上げで525分相当。[GitHub の料金条件](https://docs.github.com/en/billing/concepts/product-billing/github-actions) と公開リポジトリの標準ランナー構成から計算料金は推定0ドル。ストレージと請求明細は未確認。

swift-test が12189秒で全占有の64%。失敗ステップは ShellCheck 33件、Swift Build 27件、Test 8件などで同じ実行内に重複あり。待機短縮よりビルド失敗の早期検出を優先する根拠になる。現行 line-smoke は既に結果確認だけなので過去の重複実行を現在の削減余地に含めない。CI設定は変更しない。
