# アーキテクチャ

## 1. 設計目標と中心アイデア

`sshcomm` が解こうとしている課題は、

- `comm`（tcllib）の便利な「Tcl→Tcl のリモートスクリプティング」を使いたい
- しかし `comm` の素の TCP 接続は **平文・無認証** で、インターネット越しには使えない
- リモートホストに **エージェントを事前インストールしたくない**（`tclsh` だけ前提にしたい）

という3点です。これを次の3つの仕掛けで実現しています。

1. **SSH ポートフォワードによるトンネリング**
   `ssh -L lport:localhost:rport` でローカルの `lport` をリモートの `rport` に転送し、
   `comm` の TCP 通信をこのトンネルに通す。暗号化・認証は SSH に委譲する。

2. **コード転送（code shipping）によるブートストラップ**
   ローカル側が自分の名前空間（proc/ 変数 / ensemble）を Tcl ソースへシリアライズし
   （`::sshcomm::definition`）、SSH の stdin 経由でリモート `tclsh` に流し込んで再構築する。
   リモートに `comm` が無ければ `comm` 本体も同じ方法で送り込む。

3. **Cookie による接続認証**
   フォワードされた `rport` には、リモート上の他プロセスも接続できてしまう。
   そこで、確立済みの SSH 制御チャネル経由でワンタイム Cookie を事前登録し、
   フォワードソケットを開いた直後にその Cookie を送って初めて接続が受理される。

## 2. 名前空間構成

```
::sshcomm                     本体 API・接続プール・設定・ロギング・ユーティリティ
  ::sshcomm::connection       (snit::type) ローカル側の接続オブジェクト
  ::sshcomm::remote           リモート側で動くサーバコード（definition で転送される）
  ::sshcomm::client           非推奨 API（create）
  ::sshcomm::utils            汎用ユーティリティ（utils.tcl・プラグイン）【現役】
  ::sshcomm::git-ssh-proxy    GIT_SSH プロキシ生成（git-ssh-proxy.tcl・プラグイン）【ほぼ非推奨】
::host-setup                  宣言的構成管理 DSL（hostsetup.tcl・プラグイン）【非推奨】
```

> `git-ssh-proxy`（ほぼ非推奨）と `host-setup`（非推奨）の位置づけは
> [plugins-and-hostsetup.md](plugins-and-hostsetup.ja.md) を参照。

`::sshcomm::remote` は **ローカルプロセス内にも定義として存在** しますが、実際に「サーバ」として
動くのはリモート `tclsh` 内に転送・再構築されたコピーです。ここが本ライブラリの理解の要点です。

## 3. 2チャネルモデル

1接続あたり、性質の異なる2種類のチャネルが存在します。

### (a) 制御チャネル — `mySSH`
- 実体は `open [list | ssh ... tclsh] w+` で開いた **SSH プロセスの stdin/stdout パイプ**
  （`sshcomm.tcl:298`）。
- 用途:
  - 初期ハンドシェイクの「貧者のRPC」（`remote eval`、`sshcomm.tcl:321`）
  - コード転送（`remote redefine` / `remote setup`）
  - Cookie 登録（`forward new` から `remote eval [cookie-add ...]`）
  - keepalive 行とリモート出力の受信（`remote readable`、`sshcomm.tcl:484`）
- リモート側では `::sshcomm::remote::control`（`sshcomm.tcl:869`）が stdin を `fileevent` で監視し、
  受信した完全な Tcl コマンドを `uplevel #0` で評価する。

### (b) comm チャネル — フォワードされた TCP ソケット
- `ssh -L` で張ったトンネル上に作る、実際の `comm` 接続。
- `comm new` のたびに新しいソケットを開く（複数の `comm` を1本のSSH上に多重化可能）。
- ここを `comm::comm send` のトラフィックが流れる。

> 制御チャネル＝「メタな指示と認証」、comm チャネル＝「実際のRPCペイロード」という分業。

> **制御チャネルのソケット化（実装済み・opt-in）**: 既定の `pipe` モードでは制御チャネルが SSH の
> stdin/stdout パイプを占有するため、リモートの stdout/stderr をアプリが自由に使えない。
> `-control-channel socket` を指定すると、`connect` 完了直後に制御チャネルを Cookie 認証付きの専用
> 転送ソケット（`accept__control`）へ**ハンドオフ**し、stdin を切り離してパイプをアプリの stdout に
> 開放する。以降の制御 RPC は per-seq `vwait`＋demux（`control-readable`）で送受信する。
> 設計の詳細・残課題は [improvement-notes.md](todo/improvement-notes.ja.md) §0。

## 4. 接続確立シーケンス

`connection connect`（`sshcomm.tcl:238`）は次の3段からなります。

### 4.1 `remote open`（`sshcomm.tcl:248`）

1. **リモート空きポート探索**: `rport` 未指定なら、`probe-remote-port`（`sshcomm.tcl:500`）が
   `ssh ... tclsh` を1回起動し、リモート上で `socket -server ... 0` を使った空きポート検出
   （`probe-port`、`sshcomm.tcl:130`）を実行して `rport` を得る。
   その後 `-wait-after-probe`（既定150ms）だけ `after` で待つ（`XXX: event loop`）。
2. **ローカル空きポート探索**: `lport` 未指定／0 なら `::sshcomm::probe-port` で取得。
3. **ssh コマンド組み立て**:
   ```
   set cmd [$self sshcmd {*}[$self forwarder] {*}$options(-ssh-args) {*}$host]
   ```
   - `forwarder` = `-L localhost:lport:localhost:rport -o ExitOnForwardFailure=yes`（4.4 参照）
   - `-ssh-args` はフォワーダとホストの間に挿入（このブランチ `15-ssh-args` で追加）
   - `-ssh-verbose` 時は `ssh` 直後に `-v` を挿入
4. **環境・sudo の付与**: `-env`（および `-env-lang`）で `env NAME=value...`、`-sudo` 時は
   `-sudo-askpass-path`（外部ヘルパ→`sudo -A`）または `-sudo-askpass-command`（Tclコールバック→`sudo -S`）。
   このとき環境変数は sudo 自身に渡す（`sudo -A NAME=value... tclsh`、§14）。
5. **パイプを開く**: `set mySSH [open [list | {*}$cmd] w+]`、行バッファかつ UTF-8 に設定。
   最初に送る 1 行で、リモートの `stdin` / `stdout` / `stderr` も UTF-8 にする（§14）。
6. sudo を `-S`（askpass-command）で使う場合、`[sudo]` プロンプトを `remote expect` で待ち、
   パスワードを送る（`XXX: This can block`）。

### 4.2 `remote prereq`（`sshcomm.tcl:383`）

1. `remote eval {list ok}` が `"ok"` を返すか健全性チェック。
2. リモートで `package require comm` を試す。
   - 成功 → `myRemoteHasOwnComm = yes`
   - 失敗 → `comm` 本体を `::sshcomm::definition ::comm` で送り込み、`package provide` してから
     `package require comm` を再実行（`myRemoteHasOwnComm = no`）。

### 4.3 `remote setup`（`sshcomm.tcl:397`）

1. リモートの stdout/stderr を行バッファに設定。
2. `remote redefine` → `current-definition`（`sshcomm.tcl:375`）で
   `::sshcomm` ＋プラグイン名前空間の定義を生成し、`remote eval` で転送。
3. リモートで `::sshcomm::remote::setup $rport ...` を起動（後述）。
4. 戻り値が `"OK port $rport"` であることを確認。
5. ローカル側で `fileevent $mySSH readable [list $self remote readable]` を設定し、
   制御チャネルを非同期受信モードへ。

### 4.4 探索したポートを先に取られた場合

フォワードのポートは探索（`probe-port`、`probe-remote-ports`）で決め、少し後（ssh の認証後）に bind する。
その間、そのポート番号は誰のものでもない。

- **フォワードに bind アドレスを明示する**（`-L localhost:lport:...`、`-R localhost:askpass-rport:...`）。
  省略すると、ssh（`-L`）と sshd（`-R`）は `127.0.0.1` と `::1` の両方を試し、**どちらか一方**でも
  bind できれば成功として扱う。他者が `127.0.0.1:PORT` を持っていると、フォワードは `[::1]:PORT` だけに
  でき、`127.0.0.1` につなぐ側（comm の cookie を送るローカル側、cookie を送る askpass ヘルパー）は
  その他者と話してしまう。
- **`-o ExitOnForwardFailure=yes` を常に付ける**（unix）。bind できないフォワードがあると、ssh は
  リモートのコマンドを起動する前に終了する。cookie はどこにも送られない。
- **`connect` が再試行する**（`connect-handshake`。最大 `-connect-retries` 回、既定 2）。
  ssh がハンドシェイクの前に終わったとき、ssh の stderr の内容からこの失敗を見分け
  （`::sshcomm::forward-failure`）、該当するフォワードのポートを探索し直す。
  リモートサーバが `-rport` で待ち受けられなかった場合も同じ経路を通る。`remote::setup` は
  ローカル側を待たせたままにせず、`ERROR listen ...` を返す。
- 再試行を使い切ると、どのポートが取られていたかをエラーで示す（errorCode は `SSHCOMM PORT 種別...`）。
  それ以外の理由で ssh が早く終わった場合は再試行しない。エラーメッセージには ssh の出力が付く。
- 制限: `-ssh-verbose`（または `-debug`）で、かつ `-remote-stderr channel` でない場合、ssh の stderr は
  ローカルの stderr に直接出る。sshcomm は理由を読めないので、再試行しない。接続が安全に失敗する点は同じ。
- plink（Windows）には `ExitOnForwardFailure` が無いので、bind アドレスの明示だけが効く。

## 5. リモート側サーバの構造（`::sshcomm::remote`）

転送先のリモート `tclsh` 内で動くサーバ部分。

- **`setup port args`**（`sshcomm.tcl:752`）:
  `comm::comm` を destroy して作り直し、`socket -server accept $port` でサーバ起動、
  30秒ごとの `keepalive`、stdin の `control` fileevent を登録、`"OK port $port"` を出力、
  最後に `vwait forever` で **stdin から直接 read してしまわないよう** イベントループに入る。
- **`accept sock addr port`**（`sshcomm.tcl:773`）:
  接続元アドレスを `peer-allowed` で検査し、ループバック（`127.*`・`::1`）と、明示的に bind したアドレス以外は
  `attackers` に計上して即 close（`note-attacker`。表は 1000 キーを超えると破棄され、際限なく増えない）。
  待ち受けアドレスは `-listen-addr` で決まる。ローカル側が既定で `-localhost`（`127.0.0.1`）を渡すので、
  全インターフェイスではなくループバックだけで待ち受ける。`-listen-addr *` で従来どおり全インターフェイスになるが、
  その場合も接続元の検査は残る。
  1行目を Cookie として受信し、`cookie-del`（`sshcomm.tcl:834`）で検証・消費。
  Cookie の `kind` に応じて `accept__$kind` ハンドラへディスパッチ。
  - `accept__comm`（`sshcomm.tcl:819`）: `::comm::comm new $sock` ＋ `::comm::commIncoming` で
    既存ソケットを `comm` の機構に接続。
  - `accept__raw`（`sshcomm.tcl:814`）: ソケット識別子を返すだけ（`rchan` 用の生ソケット）。
- **`cookie-add` / `cookie-del`**（`sshcomm.tcl:828` / `827`）: ワンタイム Cookie の登録・検証・削除。
- **`keepalive msec`**（`sshcomm.tcl:864`）: 定期的に `pid/時刻` を stdout に出力（接続維持・死活）。
- **`control fh`**（`sshcomm.tcl:869`）: stdin から受け取った **完全な Tcl コマンドを** `uplevel #0` で評価。
  これが制御チャネル経由 RPC の受け口。

## 6. Cookie 認証の流れ（`forward new`）

`forward new spec`（`sshcomm.tcl:417`）が1本のフォワード接続を確立する手順:

1. **Cookie 生成**: `[clock seconds].[rand]`。
2. **登録**: 確立済み制御チャネル経由で `remote eval [cookie-add $cookie $spec]`。
   `spec` は接続種別（`comm` または `raw`）。
3. **フォワードソケットを開く**: `socket $localhost $lport`（→ リモート `rport` へ転送）。
4. **Cookie 送信**: ソケットの1行目として Cookie を送る。これが無いとリモートは接続を拒否。

リモート `accept` 側がこの Cookie を検証して、種別に応じたハンドラへ渡す（第5節参照）。

## 7. comm チャネルの生成（`comm new`）

`comm new`（`sshcomm.tcl:437`）:

1. `forward new comm` で Cookie 認証済みのフォワードソケットを得る。
2. `comm init sock`（`sshcomm.tcl:448`）で **`comm` の接続確立を手動で再現**:
   - `::comm::comm new $sock`
   - comm id を `[list $myLastCommID $host]` で採番
   - `::comm::commNewConn` を呼び、`offerVers`/`port`/`defVers` をソケットに書き込む
     （通常 `comm` が自前の connect/listen で行う handshake を、既に開いたトンネルソケットに対し代行）。
3. 利便のため `proc ::$cid args "comm::comm send [list $cid] \$args"` を定義
   （`$cid command args...` という糖衣構文。コード中に `# Too much?` のコメントあり）。

`comm forget`（`sshcomm.tcl:467`）は `comm shutdown` ＋ ソケット名衝突回避の後始末を行う。

## 8. コード転送（`::sshcomm::definition`）

ローカルの名前空間ツリーを **再評価可能な Tcl ソース** へシリアライズする中核機能。

- `definition-of-proc proc`（`sshcomm.tcl:662`）: `info args`/`info default`/`info body` から
  `proc` 定義を文字列再構成。
- `definition {ns args}`（`sshcomm.tcl:674`）: 指定名前空間（および追加名前空間）について
  - 祖先名前空間の `namespace eval ... {}`（`namespace-ancestry`、`sshcomm.tcl:723`）
  - 配下の全 `proc` 定義
  - 全変数（配列は `array set`、スカラは `set`）
  - `namespace export` パターン
  - `namespace ensemble`（存在すれば `namespace ensemble create` を再構成。`-parameters` は 8.5 非対応のため条件付きで除去）
  - 子名前空間を **再帰的に** 展開
  を1つの大きなスクリプトに連結して返す。

これにより `::sshcomm`（＋ `-plugins` で渡された名前空間、必要なら `::comm`）を
丸ごとリモートに再現できる。`current-definition`（`sshcomm.tcl:375`）が
`-plugins` を織り込んでこれを呼ぶ。

> `definition` 機構そのもの（`::sshcomm` / `::comm` の転送）は中核で**現役**だが、
> **任意の追加プラグインを `-plugins` で転送する使い方は実験的**（~10年使用実績なし、テスト免除）。
> 詳細は [plugins-and-hostsetup.md](plugins-and-hostsetup.ja.md) §1。

## 9. rchan（リモートチャネル）— 実験的機能

リモートのファイル／チャネルの内容をローカルへストリームする実験機能
（`sshcomm.tcl:618` 以降、`snit::method` で別定義）。

- **`rchan socketpair`**（`sshcomm.tcl:649`）: `forward new raw` で生ソケット対を作り、
  `(localSock, remoteSock)` を返す。
- **`rchan reader cid script`**（`sshcomm.tcl:628`）: リモートで `script` を実行してチャネルを得て、
  `chan copy` でソケット対へ流し込む。完了時に `::sshcomm::close-all` で後始末。
- **`rchan open cid fileName`**（`sshcomm.tcl:618`）: リモートファイルを開いて読み出し用に返す
  （現状 `access=r` のみ対応）。

## 10. sshcmd プラットフォーム抽象化

実際に起動する ssh コマンド行は `sshcmd`（`sshcomm.tcl:514`）が組み立て、
`-sshcmd` 明示指定が無ければ `-sshcmd-platform`（既定は `tcl_platform(platform)`）に応じて
プラットフォーム別メソッドへディスパッチします。

| メソッド | 区分 | 用途 | 生成例の骨子 |
|---|---|---|---|
| `unix sshcmd`（`:534`） | 現役 | 通常の `ssh` | `ssh [-ssh-options] -o StrictHostKeyChecking=... -T (-Y|-x) [-p port] {prefix} host` |
| `windows sshcmd`（`:561`） | **現役（重要）** | PuTTY `plink` | `plink [-P port] {prefix} host` |
| `gcloud sshcmd`（`:574`） | **実験的** | `gcloud compute ssh` | `gcloud compute ssh {platform-opts} host -- {opts}` |

> `windows sshcmd` はテスト未整備だが長年利用されており重要。`gcloud sshcmd` はほぼ未使用で
> **実験的（テスト免除）**。コードにも `# EXPERIMENTAL` を明記。[README.md](README.ja.md) の凡例参照。

関連オプション:

- `-prefer-git-ssh`（既定 yes）: `$::env(GIT_SSH)` があればそれを `ssh`/`gcloud` の代わりに使う。
- `-strict-host-key-checking`（既定 yes）→ `-o StrictHostKeyChecking=...`
- `-forwardx11`（既定 yes）＋ `$DISPLAY` 有 → `-Y`（gcloud は `-X`）、無効時は `-x`
- `-ssh-options`: `ssh`／`gcloud` 直後に挿入される追加オプション（`ssh -v` 等）
- `-sshcmd-platform-options`【実験的】: プラットフォームコマンド自体への引数（例: `gcloud compute ssh --tunnel-through-iap`）。`gcloud sshcmd` 用に追加されたもので、ほぼ未使用・テスト免除
- `parse-host-port`（`sshcomm.tcl:609`）: `host:port` 形式を分解して `-p`/`-P` を付与

> `-ssh-args`・`-ssh-options`・`-sshcmd-platform-options` の3者は挿入位置が異なる。
> 詳細と整理案は [improvement-notes.md](todo/improvement-notes.ja.md) を参照。

## 11. 接続プール

ホスト名をキーにした接続の使い回し（`sshcomm.tcl:57`〜）:

- `pooled_ssh host args`: プールにあれば再利用（**2回目以降 `args` は無視される**、コード内に疑問コメント）。
- `sshcomm::comm host` はこのプールを使う。`sshcomm::ssh` は毎回新規。
- `list-connections` / `forget host` / `forget-all`。`connection` の destructor もプール entry を掃除する。

## 12. askpass リレーとサブ接続

### 12.1 askpass リレー（`-askpass-relay yes`）

リモート tclsh の下で起動された `sudo -A` は、すべて**ローカル**のプロセスにパスワードを問い合わせる。

```
ローカル                            リモート（ログインユーザー）
askpass listener  <--- ssh -R ----  ヘルパー ($SUDO_ASKPASS)  <--- sudo -A
```

1. `remote open` がローカルのループバック（ポート 0）に listener を開き、接続ごとの cookie を作る。
   `-R` フォワード用のリモートポートは、`probe-remote-ports` が `-rport` と同じ ssh 実行で探す。
2. `forwarder` が `-R localhost:askpass-rport:localhost:listenerのポート` を足す。
   bind アドレスの明示と `-o ExitOnForwardFailure=yes` により、探索後にリモートポートを先取りされた場合、
   ヘルパーが他人と話すのではなく接続の失敗になる（新しいポートで再試行する。4.4 参照）。
3. `remote setup` の後、`remote::askpass-install` がヘルパーを
   `$XDG_RUNTIME_DIR/sshcomm-<pid>/askpass`（ディレクトリ・ファイルとも 0700）に書き、`::env(SUDO_ASKPASS)` を設定する。
   ファイルに入るのはポートと cookie だけで、パスワードは入らない。ディレクトリはリモート tclsh の終了時に削除される。
4. ヘルパーは cookie と `askpass <プロンプトの hex>` を送る。listener は `-askpass-relay-command` を呼び、
   `ok <パスワードの hex>` または `cancel` を返す。問い合わせは 1 件ずつ処理する。

リモート tclsh に中継させず `-R` を使う理由: リモートで `exec sudo -A ...` を実行するとリモートのイベントループが
止まるが、その間もヘルパーの問い合わせは通らなければならない。同じ理由で、リモートのコマンドが走っている間
**ローカル**側もイベントループにいる必要がある。そのようなコマンドは `comm send` 経由か、`-control-channel socket` での
`remote eval` で呼ぶこと。pipe モードの `remote eval` は応答を blocking の `gets` で読むので、ヘルパーに応答できない。

プロンプトの文言はリモートから来るので参考表示にとどめ、既定ダイアログのホスト名はローカルで付ける。
リモートの `sshd` がリモート TCP フォワードを許可している必要がある（`AllowTcpForwarding yes|remote`）。

### 12.2 サブ接続（`$conn sudo`, `$conn subconnection`）

```tcl
set conn [sshcomm::connection %AUTO% -host h -askpass-relay yes]
set root [$conn sudo]                 ;# リレー経由で 1 回だけパスワードを聞かれる
set cid  [$root comm new]
comm::comm send $cid {exec systemctl restart foo}
```

親接続のリモート tclsh が、2 つ目の tclsh にとっての ssh の役をする:

- **制御路**: 親が生のフォワードソケットを 1 本渡す（`rchan socketpair`）。
  `remote::spawn-relay` が `{*}$launcher tclsh` を起動し、その stdin/stdout をこのソケットに接続する。
  サブ接続にとって、このソケットが通常の接続の ssh パイプにあたる。
- **フォワード**: 2 つ目の tclsh は通常の `remote::setup` を実行し、自分で選んだループバックのポートで listen する
  （ポート 0 指定なので、探索も先取りの競合もない）。`forward open` は親からもう 1 本生ソケットを取り、
  `remote::splice-connect` にそのポートへ繋がせる。cookie のハンドシェイクは変更なしで動く。
- 新しい tclsh からの最初の 1 行は、blocking の `gets` ではなく `vwait` で待つ。その時点で `sudo` が
  リレー経由でパスワードを聞いている可能性があるため。

サブ接続の通信はすべて親のリモート tclsh のイベントループを通る。そこで長い blocking `exec` をすると、その間
サブ接続も止まるので、重い処理はサブ接続側で行うこと。`sudo` は sudoers に `requiretty` が無い設定で使う。

サブ接続は親の `-env` を引き継ぎ、自分のランチャに適用する（§14）。

## 13. リモートセッションの後始末（`-on-disconnect hup`）

sshcomm は pty なし（`ssh -T`）で ssh を実行する。そのためリモート tclsh の stdout / stderr は
`sshd-session` へのパイプで、切断時に SIGHUP を送るものもいない。この結果、次の 2 つが切断後も
`sshd-session` プロセスを残す:

- リモートで起動され、セッションの stdout か stderr を握ったままのプロセス
  （comm スクリプトからの `exec cmd &` など。stdin だけなら影響しない）。
- `exec` でブロック中のため EOF に気付けないリモート tclsh 自身。

`-on-disconnect hup` では、監視プロセスがこの両方を片付ける:

1. `remote setup` の後、`disconnect-watch install` が forward ソケットをもう 1 本開き（`forward new watch`）、
   開いたままにする。このソケットには何も送らない。
2. リモートでは `accept__watch` が監視プロセスを起動する（`remote::watch-spawn`）。そのソケットを stdin、
   `/dev/null` を stdout / stderr にした小さな `sh` プロセスで、リモート tclsh には依存しない。
3. ソケットが EOF になると（destroy、ローカルの終了や kill、ssh やネットワークの断）、監視プロセスは 1 秒待って
   生きているリモート tclsh が自分で終了・後始末できるようにし、askpass ヘルパーのディレクトリがあれば消し、
   `pkill -HUP -s <セッション ID>` を実行する。ssh セッションに残った全プロセスが、端末のハングアップと同様に
   SIGHUP を受ける。

補足:

- 接続が切れても残したいバックグラウンドジョブは、セッションから出し（`setsid cmd ... &`）、
  stdio も切り離す（`</dev/null >/dev/null 2>&1`）こと。
- `hup` のサブ接続は `setsid` 経由で起動され、自前の監視プロセスを持つ。サブ接続だけを destroy しても
  親には影響しない。親が消えると、親が中継していたソケットが閉じるので、サブ接続の監視プロセスも動く。
- リモート tclsh は監視用ソケットの自分側を開いたままにする。Tcl のソケットの `close` は
  `shutdown(SHUT_RD)` を行うので、閉じると監視プロセスが即座に EOF を受け取ってしまう。
- 監視プロセス自身は SIGHUP を無視する。同じセッションで 2 つの監視プロセスが同時に動いても、
  互いを先に止めてしまわないため。
- Linux 専用（`pkill -s`、`setsid`、`ps -o sid=`）。

### 13.1 対象外: Google Cloud の IAP トンネル経由の接続

`-on-disconnect hup` が扱うのは、リモートのセッションに残ったプロセスである。これとは別に、sshd から見て
クライアントが切断していないために `sshd-session` が残ることがある。次の設定で到達するホストでは、
sshcomm に限らずどの ssh でも起きる:

```
ProxyCommand gcloud compute start-iap-tunnel <instance> %p --listen-on-stdin ...
```

ssh は終了時に ProxyCommand へ SIGHUP を送る。`gcloud compute start-iap-tunnel` はそこで WebSocket の
CLOSE フレームを送らずに止まり（Google Cloud SDK 596.0.1 で確認）、IAP から VM への接続が張られたまま残る。
このときの `sshd-session` はパイプを持たず、TCP 接続だけが残っている。

トンネルに SIGHUP を無視させる。ssh がパイプを閉じたときの stdin の EOF で、CLOSE を送ってから終了する:

```
ProxyCommand env --ignore-signal=HUP gcloud compute start-iap-tunnel <instance> %p --listen-on-stdin ...
```

- `nohup` は使わないこと。ssh の stderr が端末のとき、`nohup` は ProxyCommand の stderr を stdout へ
  付け替える。その stdout は ssh の通信路そのものである。
- `--ignore-signal` の無い `env` の場合: `ProxyCommand sh -c 'trap "" HUP; exec gcloud ...'`
- `~/.ssh/config` を書き換えるワンライナー（元のファイルは `config.bak` に残る。再実行しても安全）:

  ```sh
  perl -i.bak -pe 's{^(\s*ProxyCommand(?:\s*=\s*|\s+))(?!.*--ignore-signal)(?=.*\bgcloud\S*\s+compute\s+start-iap-tunnel\b)}{$1env --ignore-signal=HUP }i' ~/.ssh/config
  ```

- サーバ側では、`sshd_config` の `ClientAliveInterval 60` と `ClientAliveCountMax 3` で、応答しなくなった
  クライアントを数分で切断できる。クライアントの設定に依存しない。
- 実験的な `gcloud sshcmd`（`gcloud compute ssh`）は ProxyCommand を内部で組み立てるので、この方法は使えない。

## 14. エンコーディングとリモートの環境変数（`-env`）

### 14.1 制御パイプは常に UTF-8

リモートの tclsh は、たいてい C ロケールで起動する。`ssh host command` はログインシェルを経由しないし、
`SendEnv LANG LC_*` はサーバ側に対応する `AcceptEnv` がある場合しか効かない。そのままでは標準チャネルが
`iso8859-1` になる。そこで、どのリモート tclsh にも最初の 1 行として
`::sshcomm::remoteInitScript`（ASCII のみの 1 行）を送り、`stdin`・`stdout`・`stderr` を UTF-8 にする。
ローカル側のパイプも UTF-8 にする（`::sshcomm::utf8-channel`）。これはすべての起動経路で行われ、
どちらのロケールにも依存しない。

- `stderr` も揃える。リモート tclsh の 3 つの標準チャネルが一致するようにするため。
  `-remote-stderr channel` のとき、ローカル側はこれを UTF-8 として読む。
- ローカル側が Tcl 9 の場合、UTF-8 でないバイト列（別のエンコーディングで書くリモートの子プロセスなど）は
  U+FFFD に置き換える（`-profile replace`）。置き換えないと、それ以降の `gets` がすべて失敗する。

これで直るのは**チャネル**だけである。リモート tclsh の `encoding system` は引き続きロケールに従い、
ファイル名・`exec` の引数・`open` の既定エンコーディングもそれに従う。現在の値は `$conn remote encoding` で分かる。

### 14.2 リモートを UTF-8 ロケールにする

Tcl 9.0 では、ロケールは起動時から正しく、かつその後も正しいままでなければならない。
`encoding system utf-8` は定着しない（次の `interp create` や `thread::create` が環境変数から決め直す）し、
すでに開いているチャネルのエンコーディングは変わらない。そのため、リモート tclsh 自体の環境変数を設定する
`-env` を用意した:

```tcl
set conn [sshcomm::connection %AUTO% -host h -env {LC_ALL C.UTF-8}]
$conn remote encoding      ;# => utf-8
```

Tcl にとって意味があるのはロケールの**名前**だけである。子プロセスは、そのロケールが実際に
インストールされているかどうかを見る（無ければ bash や perl が警告を出す）。`C.UTF-8` は現行の Linux
ディストリビューションにある。`-env` / `-env-lang` を指定しなければ、リモートの環境には手を加えない。

| 起動経路 | コマンド |
|---|---|
| 通常の ssh | `ssh ... env NAME=value... tclsh`（値はリモートシェル向けにクォートする）|
| 通常の ssh + `-sudo` | `ssh ... [env SUDO_ASKPASS=...] sudo -A NAME=value... tclsh` |
| `subconnection`（`-env-style env`）| `env NAME=value... {*}$launcher tclsh` |
| `$conn sudo`（`-env-style sudo`）| `sudo -A [-u user] NAME=value... tclsh` |

### 14.3 sudo

3 通りの置き方を試した（Ubuntu 24.04 の sudo 1.9.15 と Fedora 44 の sudo 1.9.17、`env_reset` 付きの
標準の sudoers）。何でも実行できるユーザ（`ALL`）と、1 つのコマンドだけ許可されたユーザの両方で確認した:

| 形式 | `ALL` ルール | 1 コマンドのみ許可 |
|---|---|---|
| `sudo NAME=value cmd` | すべての変数が設定される | `LANG` / `LC_*` は設定される。それ以外の変数はエラーで拒否される |
| `sudo env NAME=value cmd` | すべての変数が設定される | 拒否される（`env` は許可されたコマンドではない）|
| `env NAME=value sudo cmd` | `LANG` / `LC_*` は残る。それ以外は黙って落とされる | 同じ |

sshcomm は 1 番目の形式を使う。`LANG` / `LC_*` については sudoers の変更が要らず、ルールが `ALL` の場合
（または `SETENV` 付きの場合）は他の変数も設定でき、許可されない場合は変数が黙って消えるのではなく
sudo がエラーを出す。制限は次のとおり:

- 制限付きルールのもとで `LANG` / `LC_*` 以外の変数を渡すには、sudoers に `SETENV:`（または `setenv`）が要る。
- 制限付きルールのもとでは、`/` や `%` を含むロケール値は sudo の `env_check` に拒否される。
- `SUDO_ASKPASS` は sudo 自身のための変数なので、呼び出し側の環境に置いたままにする。
