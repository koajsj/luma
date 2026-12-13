#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
source "$(dirname "$0")/lib.sh"
require_install
lock_operation
require_clean_main
require_no_incomplete_restore
old=$(git -C "$APP_DIR" rev-parse HEAD)
require_split_database_version "$old" || die '旧版本升级须先完成独立账号迁移预检，保留原服务。'
git -C "$APP_DIR" fetch origin main
new=$(git -C "$APP_DIR" rev-parse FETCH_HEAD)
require_split_database_version "$new" || die '新版本不支持权限分离，当前服务和代码未更改。'
if [[ $new == "$old" ]]; then printf '已是最新版本：%s\n' "$old"; exit 0; fi
git -C "$APP_DIR" merge-base --is-ancestor "$old" "$new" || die 'main 不能快进更新，未停止服务。'
backup=$(LUMA_UPDATE_SNAPSHOT=1 bash "$APP_DIR/deploy/backup.sh")
[[ $backup == "$BACKUP_DIR/"* && -f $backup/VERSION && $(cat "$backup/VERSION") == "$old" ]] ||
    die '维护备份版本不一致，服务保持停机，请核对备份和代码。'
printf '维护备份已完成：%s\n' "$backup"
if ! git -C "$APP_DIR" merge --ff-only "$new"; then
    require_clean_main
    [[ $(git -C "$APP_DIR" rev-parse HEAD) == "$old" ]] && resume_services && health >/dev/null ||
        die "代码更新中断，请检查服务和备份 $backup。"
    die '无法快进更新，已重新启动原服务。'
fi
if ! compose config --quiet || ! compose build backend migrate || ! start_backend; then
    printf '新版本未就绪，正在恢复代码、数据库与密文文件。\n' >&2
    LUMA_RESTORE_KEEP_CODE=0 LUMA_RESTORE_CONFIRMED=1 bash "$APP_DIR/deploy/restore.sh" "$backup" ||
        die "自动恢复失败，服务已停止或状态未知。请保留备份 $backup 并人工排查。"
    die "更新失败，已恢复到 $old。"
fi
# Once the proxy starts, clients may write even if the external probe fails.
compose up -d --no-deps --wait caddy && health >/dev/null ||
    die "后端已就绪，但代理或外部就绪检查失败。可能已有新写入，不自动覆盖数据。检查 luma status，保留 $backup。"
root install -m 0755 "$APP_DIR/deploy/luma" /usr/local/bin/luma ||
    die "服务已就绪，管理命令安装失败。请检查 /usr/local/bin/luma，保留 $backup。"
printf '更新完成：%s → %s\n' "$old" "$new"
