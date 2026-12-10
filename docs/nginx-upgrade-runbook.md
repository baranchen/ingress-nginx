# NGINX 版本升级手册

> 基于 v1.30.7 升级(2026-11)总结、并在 v1.30.8 升级中按评审意见修订的标准化流程。全程约 2 小时,
> 其中 ~90 分钟是 GitHub Actions 自动构建,人工操作约 30 分钟。

## 发布架构

```
代码 push GitHub main(先不打 tag)
  └→ GitHub Actions: build-images.yaml(双架构 QEMU,唯一构建点)
       ├→ GHCR: ghcr.io/baranchen/ingress-nginx/{nginx,controller,kube-webhook-certgen}
       └→ (本地脚本,GitLab 不参与) ci/publish-harbor.sh
            └→ Harbor: manifest 级复制,GHCR/Harbor bit-for-bit 同源
```

- 构建只在 GitHub Actions;Harbor 永不本地构建
- 分发只走本地脚本 `ci/publish-harbor.sh`;GitLab CI 只承担测试门禁(MR/push),不参与构建与分发(`.gitlab-ci.yml` 中的 `publish-images` job 不作为发布路径)
- 放行条件是验证结果而非日历:CI 全绿 + 冒烟通过之前,不打 tag、不分发
- 历史 tag 的单架构镜像(v1.30.2/5/6 期)不迁移,新 tag 起全为双架构

## 升级步骤

### 1. 代码修改(~30 分钟)

```bash
OLD=1.30.7   # 当前版本
NEW=1.30.8   # 目标版本
```

1. **核实新版本**:nginx.org/en/download.html(stable)+ CHANGES-$OLD 的 CVE 清单
2. **下载 tarball,算 SHA256 并验签**(SHA256 必须实测,不抄网页):
   ```bash
   curl -sLO https://nginx.org/download/nginx-$NEW.tar.gz
   curl -sLO https://nginx.org/download/nginx-$NEW.tar.gz.asc
   shasum -a 256 nginx-$NEW.tar.gz
   gpg --verify nginx-$NEW.tar.gz.asc nginx-$NEW.tar.gz   # 密钥见 nginx.org/en/pgp_keys.html
   ```
   `build.sh` 里的 SHA256 校验是注释掉的,不起作用,所以必须手工做。
   本机没有 gpg 就在记录里明确写"未验签",不要静默跳过。
3. **改文件**(参照上个版本的 diff,如 `git show 4914d318d`):
   - `images/nginx/rootfs/build.sh`:NGINX_VERSION + tarball SHA256
   - 33 个 patch 改名(`00_drop-alias-root.patch` 不含版本号,不动):
     `cd images/nginx/rootfs/patches && for f in *_nginx-$OLD-*.patch; do git mv "$f" "${f/$OLD/$NEW}"; done`
   - `TAG`、`NGINX_BASE`、`images/nginx/TAG`
   - `charts/ingress-nginx/Chart.yaml`(version/appVersion/annotation)、`values.yaml`(tag)
   - 9 个 `deploy/static/provider/*/deploy.yaml`(+aws/nlb 子目录)
   - `README.md` 中英双语(对照表、CVE 表、升级要点)、`SECURITY.md`、`Changelog.md`
   - `changelog/controller-$NEW.md`(保留历史,别删旧版)
4. **验证补丁**(必须真实应用,不能 dry-run——补丁间有依赖):
   ```bash
   cd /tmp && tar xzf nginx-$NEW.tar.gz && cd nginx-$NEW
   for p in /path/to/repo/images/nginx/rootfs/patches/*.patch; do
     patch -p1 -s < "$p" || echo "FAILED: $p"
   done
   ```

### 2. 本地门禁(全绿才提交)

```bash
helm unittest charts/ingress-nginx        # 必须 140/140
helm lint charts/ingress-nginx
~/go/bin/helm-docs --chart-search-root charts && git diff --exit-code charts/ingress-nginx/README.md
bash -n images/nginx/rootfs/build.sh
sh ci/ah-lint.sh                          # artifacthub 注解校验;到 GitHub 需要代理时加 HTTPS_PROXY=
```

`ci/ah-lint.sh` 在 Docker 里跑与 CI 同版本的 `ah lint`,退出码原样返回,可以放进 `&&` 链。
v1.30.8 的教训:`Chart.yaml` 的 `artifacthub.io/changes` 里含 `:` 等字符必须整行加引号,
helm lint / helm unittest 都不查这个,只有 `ah lint` 查。写法示例:

```yaml
  artifacthub.io/changes: |
    - "Upgrade NGINX from 1.30.7 to 1.30.8 (security fix: CVE-2026-132779)"
```

这一栏只写**本次**的变更,不要把上一版的两三行留下来。

两项硬门禁(必须脚本核对,不靠目视):

a. **版本一致性**:`build.sh` 的 NGINX_VERSION、`TAG`、`images/nginx/TAG`、`Chart.yaml` 的 appVersion、`values.yaml` 的 tag
   五处一致,且这些文件里不再出现 `$OLD`。
b. **补丁树等价**:对 `$OLD` 和 `$NEW` 源码树分别顺序打完 34 个补丁,`diff -rq` 两棵树,
   差异必须恰好等于上游两版 tarball 之间的差异(`diff -rq nginx-$OLD nginx-$NEW` 的输出)。
   差异多一个文件,就说明某个补丁在新版本上的落点变了。

⚠️ CVE 严重级别必须对照 https://nginx.org/en/security_advisories.html
(major→High, medium→Medium, minor→Low),中英两表同口径。

### 3. 提交并推送(先不打 tag)

```bash
git add -A images/nginx/rootfs/patches   # 收口 patch rename(否则 commit 带两套)
git add -u && git add changelog/
git commit -m "feat: upgrade NGINX from $OLD to $NEW"
git fetch github                                   # 先确认能快进
git push github HEAD:main && git push gitlab HEAD:main
```

push main 会自动触发 build-images.yaml(上次实测 1 小时 43 分)、CI 和 Chart 三个 workflow。
重复构建会被 concurrency 串行;若 main 与分支各跑一次,cancel 掉一次。

### 4. 等三个 workflow 结束,再验证 GHCR

三个 workflow 都要结束:「CI」「Build and Push Images」「Chart」(后者只做 lint)。
CI 里做 helm-docs 漂移检查的是「Chart / Lint」job 的 Check docs 步骤(不是「Verify Doc generation」)。

基镜像在 CI 内部的流转(2026-11 修复):`Build` job 本地构建基镜像后,直接用 `NGINX_BASE` 里的
完整引用名打 tag,并把它一并存进 `docker.tar.gz`;e2e 脚本再把它 `kind load` 进集群。
所以 e2e 的辅助 Pod 用的是 CI 自己刚构建的基镜像,**不依赖 GHCR 上是否已发布**,升级的首次 push 就能跑完整 CI。
基镜像步骤没执行时(只改 Go/chart 的 push),`Build` job 会拉取已发布的 `NGINX_BASE`。

存进缓存的基镜像必须是**单平台**形态。多架构引用只拉了一个平台时,`docker save` / `kind load` 会报
`ctr: content digest …: not found`(ctr 用 `--all-platforms` 导入,去找缺失的另一个架构)。
所以拉取时要先解析出 `$PLATFORMS` 的**平台 digest**,再按那个 digest `docker pull`,而不是按 tag/索引拉。
`imagetools inspect --format` 里用的是 Go 结构体字段名(首字母大写):`.Platform.OS`、`.Platform.Architecture`、`.Digest`。

红了就停下来报告,先看「Build NGINX Base image」是 success 还是 skipped/failure,连同日志一起给出。

```bash
gh run list --branch main --limit 5
# 三个都绿后:
docker run --rm --platform linux/amd64 ghcr.io/baranchen/ingress-nginx/nginx:v$NEW nginx -v
docker run --rm --platform linux/arm64 ghcr.io/baranchen/ingress-nginx/nginx:v$NEW nginx -v
docker run --rm --platform linux/amd64 --entrypoint /nginx-ingress-controller \
  ghcr.io/baranchen/ingress-nginx/controller:v$NEW --version
```

三个输出都应含新版本号。

### 5. 冒烟(kind)

在 kind 集群用新镜像装 chart,Pod ready 后访问一个测试 Ingress。
有条件再加 HTTPS 后端的大请求体和大响应各一次,对照 `$OLD`(看传输完成、无 502/504、worker CPU 无空转)。
做不了就明确记录"冒烟未做"。

v1.30.8 冒烟踩过的坑,每一条都花了半小时以上,照下面做可以避开:

| 坑 | 规避 |
|---|---|
| 两套 chart 都用默认 IngressClass `nginx`,互相抢 Ingress | 每套独立的 `ingressClass` + `ingressClassResource.name` + `controllerValue` |
| `configuration-snippet` 注解被 controller 拒绝(`allow-snippet-annotations: false`),**整个 Ingress 被丢弃**,不生成 server 块,请求落进默认 server(大体 413、其余 404) | 不要用 snippet。HTTPS 后端用 `proxy-ssl-*` 这一组官方注解,它们**不能单用**,完整配方见下一张表的第一行 |
| Ingress 规则没写 `host`,带 IP 的 Host 头不匹配,同样落到默认 server | 规则写 `host:`,客户端请求带 `-H "Host: …"` |
| kind 的 hostPort 绑在**节点容器**的 netns,macOS 宿主机 `curl 127.0.0.1:端口` 连不上(`http=000`) | 客户端从另一个不跑被测组件的节点内发起(`docker exec <node> curl …`),目标写 controller 所在节点的 InternalIP |
| 默认 `hostPort.ports.https` 设成 `0` 无效,Helm 把 `0` 当空值回退到 443,两套冲突 | 给每套一个真实的独立端口 |
| 镜像有 `root`/`alias` 指令(`00_drop-alias-root.patch` 刻意移除),不能当静态文件服务器 | 后端用 `content_by_lua` 分块输出 |
| 容器内 BusyBox `wget` 不认 `no_proxy`,访问 `127.0.0.1` 被 Docker 注入的 `HTTP(S)_PROXY` 送到代理,回 502 | 用 `curl --noproxy '*'` |
| 多架构镜像只拉了一个平台就 `kind load`,报 `ctr: content digest … not found` | 先把 amd64 和 arm64 两个平台都 `docker pull --platform`,再 load |
| 用 `jsonpath items[0]` 取 Pod,`rollout restart` 后拿到的是正在终止的旧 Pod,工具文件拷错地方 | 只选 Ready 的 Pod:`--field-selector=status.phase=Running` + `.items[?(@.status.containerStatuses[0].ready)]` |
| 在 `kubectl exec … sh -c '…'` 里嵌套 awk/引号读 `/proc`,多层转义后静默返回空,CPU 读数恒为 0 | 把读取脚本写成文件 `kubectl cp` 进 Pod 再 `sh /tmp/x.sh` |
| 判断 Ingress 是否被接管时 grep `server_name xxx`,实际生成的是带引号的 `server_name "xxx" ;` | grep `## start server xxx`,或直接发请求看 access log 的 `upstream_addr` |

v1.30.9 冒烟又踩到(或核实出)的几条,接在上表之后:

| 坑 | 规避 |
|---|---|
| **HTTPS 后端的 SNI / 证书校验**:`proxy-ssl-*` 注解在本实现里**不能单用**。没有 `proxy-ssl-secret` 时 parser 直接返回空配置(`proxyssl/main.go` 的 `Parse` 开头),`proxy-ssl-server-name`、`proxy-ssl-name` 根本不会被读取;server 级的模板还把这两条指令嵌在"有 CA 且 `proxy_ssl_name` 非空"的条件里。所以只写 `proxy-ssl-server-name` + `proxy-ssl-name` 时后端 TLS 配置**一条都不会生成**,且不报错 | 五个注解一起上,冒烟实测生效的配方:`backend-protocol: "HTTPS"` + `proxy-ssl-secret: "<ns>/<secret>"`(Secret 里要有 `ca.crt`)+ `proxy-ssl-verify: "on"` + `proxy-ssl-name: "<与后端证书 SAN 匹配的名字>"` + `proxy-ssl-server-name: "on"`。`proxy-ssl-name` 既是证书校验用的名字(必须匹配 SAN,否则 `verify on` 时握手失败),也是通过 SNI 发给后端的名字;`proxy-ssl-server-name` 负责真的把 SNI 发出去,后端有多个证书时靠它选证书。取值只认 `"on"`/`"off"`,写 `"true"` 会静默回落成 `off`。验证:生成的配置里应出现 `proxy_ssl_verify on` 与 `proxy_ssl_server_name on` |
| 滚动升级需要先起新 Pod,**且所有可调度节点的目标端口都已被占用**时,`helm upgrade` 换镜像会调度死锁:新 Pod 抢不到 hostPort 一直 Pending,旧 Pod 又等新 Pod ready 才退。单副本 + hostPort 本身并不足以触发——冒烟当时是用 nodeSelector 把 controller 限制到了唯一的 ingress 节点,才凑齐这个条件 | 先看 `kubectl describe pod` 的调度事件。有其它可调度节点时新 Pod 会落在那里,不需要动旧 Pod;确实没有时手动 `kubectl delete pod` 旧 Pod,或冒烟环境临时去掉 hostPort / 放宽 nodeSelector |
| controller 默认 access log 是**纯文本**格式(`log-format-escape-json` 默认 `false`),按 JSON 字段名 grep(如 `upstream_addr`)恒为 0,容易误判成"没有请求" | 要看字段时先确认 log-format 配置再 grep。纯文本行从右往左依次是 `req_id`、`upstream_status`、`upstream_response_time`、`upstream_response_length`、`upstream_addr`。想换成 JSON 时**两个键要一起设,且都放在 Helm values 的 `controller.config` 层级下**(`controller.config.log-format-escape-json` / `controller.config.log-format-upstream`;它们是 controller ConfigMap 的键,经 chart 透传):`log-format-escape-json: "true"` 只给 `log_format` 加 `escape=json`(仅转义变量值),格式串仍是默认的纯文本;必须同时把 `log-format-upstream` 设成 JSON 格式串(示例见 `docs/user-guide/nginx-configuration/configmap.md` 的 `log-format-upstream` 一节,按需补上 `upstream_addr` 等字段)。两个键若写在 values 顶层,渲染出的 ConfigMap 里**一个日志键都没有**,而 `helm lint` 照样通过,不会有任何提示。注意数值型的 `upstream_*` 字段在"没有上游"的请求上为空,要加引号,否则输出 `":,"` 不是合法 JSON;格式串含逗号,用 values 文件传,不要用 `helm --set`(逗号会被当分隔符吃掉) |

判定"通过"前先核对测量本身:controller 的 CPU 不可能是 0.000,access log 的请求数不能是空,
传输耗时和字节数要对得上。这些数字看着"太完美"时,先怀疑测量工具。

冒烟结束后清理:`kind delete cluster`(匿名卷随集群释放)、`kindest/node` 镜像、`kind` 网络、kubeconfig 里的 kind context。
注意 `kind create` 会把 `kubectl` 当前 context 切走,删集群后留空。
想省掉这步恢复,建集群时用 `kind create cluster --kubeconfig <临时文件>`,集群的 context 就写进该文件,`~/.kube/config` 全程不动;
后续 `kubectl` 用 `KUBECONFIG=<临时文件>` 指过去,收尾时把该文件一并删掉。
流程里并不创建本地 `smoke-*` tag(镜像直接用 GHCR 上的版本 tag),收尾时确认 `docker images` 无残留即可。

### 6. 验证全部通过后,才在通过的那个 commit 上打 tag

```bash
git tag v$NEW && git push github v$NEW && git push gitlab v$NEW
```

不要 force 挪 tag。发布后「kubectl plugin」workflow 会失败(`.goreleaser.yaml` 还指向上游仓库),是已知问题。

### 7. 分发到 Harbor(本地脚本,唯一路径)

```bash
# 前置:docker login reg.yondervision.com.cn:8081
# 访问 GHCR 慢或挂起时先设代理(端口按本机实际)。buildx CLI 不继承 Docker daemon 的内建代理,
# 所以 daemon pull 很快不代表这个脚本也快:v1.30.9 发布实测不带代理时 CLI 直连挂起 20 分钟以上,
# 带上代理后三个镜像 75 秒复制完。Harbor 流量脚本会自动并入 no_proxy,不用额外配置。
export HTTPS_PROXY=http://127.0.0.1:7890
TAG=v$NEW WITH_LATEST=0 sh ci/publish-harbor.sh
# 只发版本 tag,不移动 latest;latest 与对外发布时间由负责人决定
# 幂等可重跑;自动验证双架构;镜像已在 Harbor 时约 30 秒,首次分发约 1-2 分钟
```

需要回拨时:`TAG=v$OLD sh ci/publish-harbor.sh`。

### 8. GitHub 收尾

```bash
gh release create v$NEW --title "v$NEW — NGINX $NEW (stable)" --notes "..."  # 参照上个 release 模板
gh repo edit --description "Community-maintained fork of kubernetes/ingress-nginx with NGINX $NEW"
```

Release 说明里记录 nginx / controller / certgen 三个镜像在 GHCR 和 Harbor 的 digest:
发布过程会连带 certgen 镜像重建、apk 包漂移,GHCR 的 controller:latest / certgen:latest 在构建时自动前移。

### 9. 检查清单

- [ ] 三个 workflow 全绿(「CI」「Build and Push Images」「Chart」)
- [ ] GHCR 双架构 + 运行验证
- [ ] 冒烟通过
- [ ] tag 打在通过验证的 commit 上
- [ ] Harbor 双架构 + manifest 确认(仅版本 tag)
- [ ] GitHub Release(Latest)+ About 描述 + 三镜像 digest
- [ ] GitLab main 已同步

## 已知坑(v1.30.7 踩过)

| 坑 | 规避 |
|---|---|
| patch dry-run 假失败 | 必须真实顺序应用 |
| GHCR package 无 Actions 写权限 | 已配置;新 package 首次发布前用 perm-smoke 验证 |
| controller 镜像缺 Go 二进制 | workflow 已修;若重写 workflow 记得保留 setup-go + 交叉编译步骤 |
| 容器内 git clone 偶发失败 | build.sh 已加 retry;仍失败 rerun 即可 |
| helm-docs 漂移 | 改 values 后必须 helm-docs 再生成,别手编 README 表格 |
| 测试断言镜像路径 | 改默认镜像路径时同步 tests/ 的期望值 |
| CVE 级别想当然 | 一律查官方 advisories |
| Harbor 是 HTTP registry | imagetools 直连会 HTTPS 报错,publish-harbor.sh 已内置 buildkitd 配置 |
