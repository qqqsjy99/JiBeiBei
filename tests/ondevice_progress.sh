#!/system/bin/sh
# Exercises mksh's shared $$ in background subshells without touching a real
# task state directory or any application data.
SRC=${1:-/data/adb/op15_backup}
T=$(mktemp -d /data/local/tmp/op15-progress.XXXXXX) || exit 1
cp "$SRC/lib/common.sh" "$T/common.sh" || exit 1
export OP15_BASE="$T"
. "$T/common.sh"
PASS=0; FAIL=0
prog_init 1000000 test
(i=0; while [ "$i" -lt 15 ]; do prog_publish 123456789 4444 running; i=$((i+1)); done) &
P1=$!
(i=0; while [ "$i" -lt 15 ]; do prog_publish 1 0 running; i=$((i+1)); done) &
P2=$!
BAD=0; SEEN=0; ITER=0
while [ "$ITER" -lt 1000 ] && { kill -0 "$P1" 2>/dev/null || kill -0 "$P2" 2>/dev/null; }; do
    ITER=$((ITER+1))
    if [ -f "$PROG" ]; then
        awk -F= 'BEGIN {split("st ph item done total speed pc eta scan up",k," ")}
            NR>10 || $1!=k[NR] {bad=1} END {exit (bad || NR!=10)}' "$PROG" || BAD=1
        SEEN=$((SEEN+1))
    fi
    sleep .005
done
wait "$P1"; wait "$P2"
if [ "$BAD" = 0 ] && [ "$SEEN" -gt 0 ]; then
    PASS=$((PASS+1)); echo "[PASS] mksh 并发进度发布无截断或残留行（读取 $SEEN 次）"
else
    FAIL=$((FAIL+1)); echo '[FAIL] 并发进度文件损坏'
fi
prog_sampler() { while [ -f "$PROG_RUN" ]; do sleep .05; prog_publish 11 0 running; done; }
prog_init 100 test
prog_start
sleep .01
prog_finish done
sleep .1
if grep -q '^st=done$' "$PROG"; then
    PASS=$((PASS+1)); echo '[PASS] 延迟采样不会覆盖最终完成状态'
else
    FAIL=$((FAIL+1)); echo '[FAIL] 完成状态被晚到的采样覆盖'
fi
check() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); echo "[PASS] $2"; else FAIL=$((FAIL+1)); echo "[FAIL] $2"; fi; }
pc() { sed -n 's/^pc=//p' "$PROG"; }
prog_init 0 test; prog_backup_plan 1 1 1 1
[ "$(pc)" = 0 ] && grep -q '^scope=backup$' "$PROG"; check $? '整次备份从0%开始'
prog_backup_stage appdata; prog_stage_total 1000
prog_publish 800 20 running; BEFORE=$(pc)
prog_scan 1; prog_stage_total 100000; prog_publish 100 0 running
[ "$(pc)" = "$BEFORE" ]; check $? '扫描重试与分母扩大均不回退'
prog_add_kb 800; prog_backup_stage userde; prog_stage_total 100
prog_publish 850 10 running
[ "$(pc)" -ge "$BEFORE" ]; check $? '切换设备加密数据不会归零'
prog_backup_stage sdcard; prog_stage_total 100
prog_publish 900 10 running; BEFORE=$(pc)
prog_backup_stage apks; prog_stage_total 100; prog_publish 900 10 running
[ "$(pc)" -ge "$BEFORE" ] && [ "$(pc)" -lt 100 ]; check $? '文件和安装包共用整体刻度'
prog_backup_stage final; prog_publish 1000 0 running
[ "$(pc)" -lt 100 ]; check $? '整理收尾之前不提前100%'
prog_finish error
[ "$(pc)" -lt 100 ] && grep -q '^st=error$' "$PROG"; check $? '失败保留进度而不冒充完成'
prog_init 0 test; prog_backup_plan 0 0 1 0
prog_backup_stage sdcard; prog_stage_total 200000000
prog_publish 100000000 100 running
[ "$(pc)" = 50 ]; check $? '190GiB量级整体百分比无32位乘法溢出'
prog_init 0 empty; prog_backup_plan 0 0 0 0
prog_backup_stage final; _prog_put "$STATE/.prog.committed" 1; prog_finish warning
[ "$(pc)" = 100 ] && grep -q '^st=warning$' "$PROG"; check $? '有遗漏的已提交任务结束100%但保留警告'
prog_init 100 restore; prog_publish 50 10 running
[ "$(pc)" = 50 ] && ! grep -q '^scope=' "$PROG"; check $? '还原不继承备份刻度'
rm -rf "$T"
echo "通过 $PASS 项，失败 $FAIL 项"
[ "$FAIL" = 0 ]
