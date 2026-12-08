# Colab SSH 接続不具合の原因と改善記録（2026-12）

同じように `google-colab-cli` + OpenSSH（`ProxyCommand` / `ControlMaster`）で Colab ランタイムへ接続する別システムでも、そのまま参照・適用できるように、2026年12月に発生した SSH 接続不具合の原因・落とし穴・改善内容をまとめた記録です。

---

## 1. 何が起きていたか

- A100 ランタイムの確保自体には成功（`[colab] Session READY.`）しているにもかかわらず、直後の SSH 接続（`wait_ssh`）が毎回 1〜2 秒で失敗し続けていた。
- 起動スクリプト（`bridge.sh`）の課金防止フック（`trap on_exit EXIT`）により、SSH 失敗＝起動失敗として **せっかく確保した A100 ランタイムを自動停止して手放してしまう** 状態になっていた。
- しかもエラーログには `SSH 接続を待っています。1/6 回目` としか出ず、実際のエラー理由が一切見えない状態だった。

---

## 2. 判明した原因と落とし穴

### 原因①（直接原因）: `google-colab-cli 0.8.0` での `HTTP 403 Forbidden`
- `/colab/ssh` の WebSocket ハンドシェイクが以下のエラーで拒否されていた：
  ```text
  [colab] Forbidden (HTTP 403): the server refused this request; the runtime-proxy token may lack permission for this action.
  ```
- **`google-colab-cli` を `0.8.0` → `0.8.1` へアップデートすることで一発で解消**した。

### 落とし穴①: `colab update --install` / `uv tool install -U` で `keyrings.alt` が消える
- `colab update --install`（内部で `uv tool install -U google-colab-cli`）をそのまま実行すると、WSL 環境で OAuth トークン保存に使っていた **`keyrings-alt`** がアンインストールされてしまい、`Could not read the OAuth token from the OS keyring (No module named 'keyrings')` で認証が通らなくなる。
- **対処**: 更新時は必ず `--with keyrings.alt` を付けてインストールする：
  ```bash
  uv tool install -U --with keyrings.alt google-colab-cli
  ```

### 落とし穴②: `google-colab-cli 0.8.1` で `colab status` の不在時終了コードが `0` → `1` に変更
- `0.8.0` ではセッション不在時に `colab status -s <name>` が終了コード `0` を返していたが、`0.8.1` からは **終了コード `1`**（出力: `[colab] Session '<name>' not found.`）を返すようになった。
- スクリプト側で `[[ $rc == 0 ]]` だけを前提にしていると、停止中を `unknown`（状態確認失敗）と誤判定する。
- **対処**: 終了コードが `0` または `1` かつ出力に `"Session '<name>' not found"` が含まれる場合に `absent` と判定する（認証・通信エラーやタイムアウト時は従来どおり `unknown`）。

### 原因②（エラーが見えなかった理由）: OpenSSH `ControlPersist` による stderr 消失
- `ssh_config` に `ControlPersist 2m` があり、`ensure_master()` が `setsid -w ssh ... -o ControlMaster=yes -N -f` で共有接続を立てている。
- OpenSSH の仕様により、`ControlPersist` 有効＋`-N -f` の組み合わせでは **`ProxyCommand`（`colab ssh --proxy-mode`）の stderr が `/dev/null` に捨てられ、エラー内容が一切出力されずに終了する**（`wait_ssh` 内の `grep -q "429"` も機能していなかった）。

### 落とし穴③（修正時に踏んだパイプ/FD ハング）
- stderr を出す目的で `ensure_master()` に `-o ControlPersist=no` を付けると、**SSH 接続が成功したあと**に `ssh -f` がバックグラウンド化しても子プロセスの `ProxyCommand` が `wait_ssh` のコマンド置換 `err="$(rssh true 2>&1 >/dev/null)"` のパイプ（stderr）を閉じず、**`wait_ssh` が永遠にハングして CU を消費し続ける**。
- さらに、呼び出し元（`bridge.sh`）が開いている `setup.lock`（FD 8）も常駐 `ssh` に継承され、停止処理の `flock` までブロックされてランタイムを止められなくなる。
- **正しい対処**:
  1. `ensure_master()` は `ControlPersist` 有効（`ssh_config` の設定どおり）のままにし、常駐 `ssh` 起動時に **`8>&- 9>&-`** を明示してロック FD を引き継がせない。
  2. 失敗時のエラー詳細取得は、`rssh true` が失敗して `$err` が空だったときだけ同期実行する診断フォールバック（`ssh "${SSH_OPTS[@]}" -o ControlMaster=no -o ControlPersist=no -o LogLevel=INFO "$SSH_HOST" true 2>&1 >/dev/null`）で行う。

---

## 3. 本リポジトリで行った改善一覧

- **`strata-colab-cli/lib/common.sh`**
  - `SSH_WAIT_RETRIES` を 6 回 → **15 回**（既定、約 2.5〜3 分）へ拡大。
  - `ensure_master()` / `stop_master()` で、応答しない残存ソケット（`~/.ssh/colab-cm-$COLAB_SESSION`）を自動削除。
  - `ensure_master()` の常駐 `ssh` 起動に `8>&- 9>&-` を追加し、ロック FD の継承・停止ブロックを防止。
  - `wait_ssh()` で失敗時のエラー末尾最大 3 行を `[ssh] ...` として stderr に出力（空なら `ControlMaster=no -o ControlPersist=no -o LogLevel=INFO` で 1 回診断）。
- **`strata-colab-cli/lib/messages.sh`**
  - `ssh_waiting` / `ssh_busy_429` の表示を `%s/%s` 形式に変更。
- **`colab-manager/bridge.sh`**
  - `state()` で `colab-cli 0.8.1` の不在時終了コード `1` に対応。
  - `colab new` の前に `stop_master || true` を追加。
  - A100 混雑時の待機を `60秒 × 10回` → **`30秒 × 20回`**（`ASSIGN_WAIT_SEC=30` / `ASSIGN_TRIES=20`）へ短縮。
- **`colab-manager/Manager.ps1`**
  - A100 確保完了時（`allocating` / `waiting-gpu` → `ssh` 等へ遷移時）に Windows バルーン通知＋通知音を追加。
- **`strata-colab-cli/test-cpu-ssh.sh` / `test-cpu-ssh.bat`**
  - A100 の CU を使わずに CPU ランタイム（別セッション名 `strata-cpu-test`）で本番と同じ `common.sh` 経路・ロック非リーク・自動停止までを事前検証できるツールを追加。
- **`delegation/HANDOFF.md`**
  - A100 確保が難しい現状に合わせて「稼働済みセッション優先・確保済みセッションは絶対に勝手に切らない」方針へ改訂。

---

## 4. 別システムに適用する際のチェックリスト

1. **Colab CLI の更新**: `uv tool install -U --with keyrings.alt google-colab-cli` で `0.8.1` 以上にする（`colab whoami` で認証が維持されていることを確認）。
2. **ステータス判定の修正**: `colab status` がセッション不在時に終了コード `1` を返す前提に合わせる。
3. **SSH マスター接続の修正**:
   - 残存ソケットの掃除（`ctl check` 失敗時に `rm -f`）を入れる。
   - 常駐 `ssh -N -f` では `-o ControlPersist=no` にせず、ロック FD（`8>&- 9>&-` 等）を明示的に閉じる。
   - 失敗時のエラー詳細を見たい場合は、失敗時専用の同期診断（`ControlMaster=no -o ControlPersist=no -o LogLevel=INFO`）で取得する。
4. **CPU ランタイムでの事前検証**: A100 でぶっつけ本番にする前に、CPU ランタイムで SSH 疎通・ロック非リーク・自動停止まで通ることを確認する。
