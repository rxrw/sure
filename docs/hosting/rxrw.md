# rxrw/sure 镜像与上游同步

## GitHub Actions 发布

在仓库的 Actions 页面查看构建进度。在 Settings → Actions → General 允许 GitHub Actions 创建 PR，确认仓库可写入自己的 GHCR 包。首次发布的包可能是私有的，可在包设置中调整访问权限，或在部署机用具备 read:packages 的账号登录 ghcr.io。构建使用 GitHub 提供的令牌，无需把部署密钥交给 CI。

推送到 `main` 或推送 `v<上游版本>+rxrw.<序号>` 标签会触发 **Publish multi-platform Docker image**。也可在 Actions 中对 main 手动运行。两个原生 Linux runner 分别构建 amd64 和 arm64 镜像，验证首次启动、登录表单、版本标记、pg_dump 和 Sidekiq 注册。PR 只测试。PR 和 main 推送分别使用目标分支和推送前版本的表结构与迁移记录演练升级。标签构建使用当前 `latest` 对应提交的数据库结构和迁移记录演练升级。发布前会校验双架构清单并实际拉取镜像核对提交号。以 publish 作业摘要为准。

- 日常推送 `main` 会发布 `ghcr.io/rxrw/sure:sha-<完整提交号>`。提交仍是分支最新版本时，同一份镜像也会标记为 `:main`。
- 发布时用当前分支已包含的上游发布版本作为前缀。推送 `v2026.12.15-alpha+rxrw.1` 会发布 `ghcr.io/rxrw/sure:v2026.12.15-alpha_rxrw.1` 并更新 `:latest`，因为 Docker 标签使用 `_` 对应 Git 标签中的 `+`。基于同一上游版本发布下一次改动时递增序号，切换上游版本时从 `rxrw.1` 开始。
- 版本镜像保留已发布的摘要。重跑早于当前发布的作业时，`:latest` 继续指向较新的发布。

## 替换现有 Compose 部署

适用于已有 `web`、`worker` 服务的部署。先确认当前应用版本、数据库主版本与目标版本的升级要求，尤其是[加密迁移及备份恢复](docker.md)。如果部署版本早于 PR 的目标分支，先用脱敏副本演练。保留当前 Compose 项目名、所有原有配置文件、卷、.env、SECRET_KEY_BASE 和加密密钥。不要同时升级 PostgreSQL。

1. 在现有部署目录记录 `docker compose images` 和旧镜像摘要。暂停写入，使用现有备份流程保存数据库、上传文件和配置，验证可恢复。有 backup 服务的版本可用 `docker compose run --rm backup create`。
2. 将本仓库根目录的 `compose.rxrw.yml` 放在原配置旁边。默认跟随 `ghcr.io/rxrw/sure:latest`。若 .env 已固定旧版，改为 `RXRW_IMAGE=ghcr.io/rxrw/sure:latest`。如需跟随开发分支，选用 `:main`。如需锁定版本，使用发布摘要中的版本标签或镜像摘要。
3. 以下命令假设原文件为 compose.yml。若已有多个 -f 参数，保留原顺序并把覆盖文件放在最后。核对输出中的数据库和缓存镜像未变。先拉取，再停后台任务，等待 Web 完成迁移。

```bash
dc() { docker compose -f compose.yml -f compose.rxrw.yml "$@"; }
dc config --images
dc pull web worker
dc stop worker
dc up -d --no-deps web
dc logs --tail 50 web
dc exec -T web curl -fsS http://127.0.0.1:3000/up
```

4. 确认 /up 为 200 且登录和原有账目正常后执行 `dc up -d --no-deps worker`。原先已启用备份定时任务时执行 `dc --profile backup up -d --no-deps backup`。将两个 -f 参数保留在后续启动命令中，避免重启时切回上游镜像。旧配置缺少 backup 服务时，先从覆盖文件中移除整个 backup 段。
5. 失败时保持暂停写入。若无不兼容迁移，可换回记录的旧镜像并重建应用服务。若已发生不兼容迁移，先按备份指南恢复匹配的数据库、文件与密钥。禁止对现有部署执行 `down -v`。

## 与上游协作

**Review upstream Sure** 合入默认分支后每小时检查一次，也支持手动运行。发现新提交时，在 rxrw/sure 创建从 we-promise:main 到本仓库 main 的 PR。已有 PR 随上游更新，不自动合并。自动创建的 PR 可能需要维护者批准运行检查。

使用相同的样例账本比较重复功能，记录操作步骤、结果准确性、数据兼容性和维护成本。冲突时从本仓库 main 新建整合分支，在本仓库合并上游并解决冲突，避免向上游 main 写入。保留 merge commit，避免压缩后重复同步。自用功能验证稳定后，从最新上游另开分支，只挑选通用功能及其测试，再向 we-promise/sure 提交 PR，排除本仓库的部署配置。

## 提前采用的功能

账户侧栏设置来自 [#5173](https://github.com/we-promise/sure/pull/5173)，包含本仓库对新版界面的适配。隐藏只改变自己的侧栏，不删除账户或历史记录。退款功能来自 #6671、#6672、#6673 和 #6706。在设置 → 偏好设置开启预览功能后，从入账交易详情关联原购买。用购买 200、退款 80 的案例验收，交易行、列表汇总和报表的净支出应为 120，解除关联后恢复。跨币种时还应检查缺少汇率的提示。

[跟踪清单](../../.github/upstream-prs.tsv) 记录每个 PR 实际采用的提交。每小时的 Actions 摘要会显示版本变化、关闭或合并状态，以及试合并结果。也可以在已登录 GitHub CLI 的干净 main 上运行 `script/review-upstream`。此脚本不修改工作区。

- 新功能从最新 main 开 `feature/<主题>`。已采用的 PR 更新时，用独立的 `sync/<主题>` 分支验证。提交历史连续时按依赖顺序合并，保留原始提交。若作者重写历史，先比较新旧差异，避免把已采用的补丁再应用一次。只在实际合入后更新清单中的 SHA。
- 上游合并后以其 main 为准。若采用 squash 或 rebase，Git 可能无法识别原提交。先比较功能、唯一索引、外键和迁移版本，再处理重复实现。已部署的迁移不可直接改号或重跑，必要时用新的迁移补齐差异。验证主线已包含等效功能后再移除跟踪行。
- 同步 PR 通过全量 Rails 测试、相关浏览器测试、空库与旧库升级检查后再合并。Git 能自动合并不代表业务结果一致。保留上一版镜像摘要与备份，生产升级由部署方确认。
- 如向外部用户提供修改后的网络服务，按仓库 AGPLv3 许可向使用者提供对应版本的完整源代码获取入口，保留许可与版权声明。
