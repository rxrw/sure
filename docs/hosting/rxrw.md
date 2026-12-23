# rxrw/sure 镜像与上游同步

## GitHub Actions 发布

在仓库的 Actions 页面查看构建进度。在 Settings → Actions → General 允许 GitHub Actions 创建 PR，确认仓库可写入自己的 GHCR 包。首次发布的包可能是私有的，可在包设置中调整访问权限，或在部署机用具备 read:packages 的账号登录 ghcr.io。构建使用 GitHub 提供的令牌，无需把部署密钥交给 CI。

推送到 `feature/docker-publish` 或 `main` 会触发 **Publish multi-platform Docker image**。也可以在工作流进入默认分支后手动选择这两个分支之一运行。两个原生 Linux runner 分别构建 amd64 和 arm64 镜像，验证首次启动、登录表单、版本标记、pg_dump 和 Sidekiq 注册。两边都成功后发布一个多架构标签 `ghcr.io/rxrw/sure:sha-<完整提交号>`。以 publish 作业摘要为准。PR 只测试。PR 和 feature/docker-publish 分支会额外使用目标主线的空数据结构演练升级。发布后会校验双架构清单并实际拉取镜像核对提交号。原项目的发布和 Render 部署入口在本仓库中跳过。

## 替换现有 Compose 部署

适用于已有 `web`、`worker` 服务的部署。先确认当前应用版本、数据库主版本与目标版本的升级要求，尤其是[加密迁移及备份恢复](docker.md)。如果部署版本早于 PR 的目标分支，先用脱敏副本演练。保留当前 Compose 项目名、所有原有配置文件、卷、.env、SECRET_KEY_BASE 和加密密钥。不要同时升级 PostgreSQL。

1. 在现有部署目录记录 `docker compose images` 和旧镜像摘要。暂停写入，使用现有备份流程保存数据库、上传文件和配置，验证可恢复。有 backup 服务的版本可用 `docker compose run --rm backup create`。
2. 将本仓库根目录的 `compose.rxrw.yml` 放在原配置旁边。把发布摘要中的整行 `RXRW_IMAGE=...` 写入原 .env。若需要按内容固定版本，可改用 `ghcr.io/rxrw/sure@sha256:...`。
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
