#!/usr/bin/env bash
# A100 の CU を使わずに、CPU ランタイムで本番と同じ common.sh 経路（wait_ssh / ensure_master / rssh / stop_master）の
# SSH 接続・ロック非リーク・自動停止を検証するスクリプト。
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"

# 本番セッション "strata" には一切触れない
COLAB_SESSION="strata-cpu-test"
export COLAB_SESSION
LOCK_FILE="$STATE_DIR/cpu-test.lock"

cleanup() {
    echo "[cpu-test] クリーンアップ中..."
    stop_master || true
    colab stop -s "$COLAB_SESSION" </dev/null || true
    rm -f "$LOCK_FILE"
    colab status -s "$COLAB_SESSION" </dev/null || true
    colab usage </dev/null || true
}
trap cleanup EXIT

echo "[cpu-test] 1. 古い共有接続を掃除"
stop_master || true

echo "[cpu-test] 2. CPU ランタイムを作成 ($COLAB_SESSION)"
colab new -s "$COLAB_SESSION" </dev/null

echo "[cpu-test] 3. setup.lock (FD 8) 相当のロックを取得して wait_ssh を検証"
exec 8>"$LOCK_FILE"
flock -n 8
wait_ssh

echo "[cpu-test] 4. 共有 SSH 接続でコマンド実行"
rssh 'uname -a; echo CPU_SSH_OK'

echo "[cpu-test] 5. 常駐 ssh が FD 8 ロックを引き継いでいないか確認"
exec 8>&-
if flock -n "$LOCK_FILE" true; then
    echo "LOCK_FREE_OK"
else
    echo "LOCK_LEAK_DETECTED" >&2
    exit 1
fi

echo "[cpu-test] 6. テスト成功。ランタイムを停止します。"
