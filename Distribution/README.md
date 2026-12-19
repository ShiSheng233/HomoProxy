# 通过自有 Homebrew Cask 分发 HomoProxy

仅面向 Apple Silicon 和 macOS 26 及以上版本。需要已用 Developer ID 签名、通过公证并装订凭证的 `HomoProxy.app`。发布者提供团队标识、应用版本、项目主页和 ZIP 的永久 HTTPS 下载地址。

```sh
python3 -IB Distribution/release.py \
  --app "$APP_PATH" --version "$VERSION" --team-id "$TEAM_ID" \
  --url "$ZIP_URL" --homepage "$PROJECT_URL" \
  --output ".build/releases/$VERSION"
```

脚本核对主应用、后台服务和本机网络扩展，并在 ZIP 解压后复查。Apple 的凭证验证可能需要联网。脚本不签名、不提交公证、不上传，也不覆盖已有目录。

将 ZIP 按原名发布到指定地址，对照同目录的 `.sha256` 核实下载内容后，再把 `Casks/homoproxy.rb` 放入自有 tap。安装命令为 `brew install --cask "$TAP/homoproxy"`，其中 `TAP` 是实际的「账户名/仓库简称」。保留 Homebrew 默认的应用程序安装位置。

## 升级、重装和卸载

1. 在 HomoProxy 停止本机代理和家庭服务。仅暂停 DHCP 或关闭窗口仍会保留后台服务。
2. 恢复主路由器的 DHCP，避开仍有效的租约。让设备重新连接并确认网关、DNS 和上网均正常。
3. 在“家庭网关”点击“移除后台服务”，退出应用，再使用 Homebrew 升级或卸载。
4. 升级完成后重新授权。恢复虚拟网关分配地址前，务必关闭主路由器的 DHCP。

Cask 发现后台通信文件仍在时会中止安装或卸载。文件不存在也不能证明网络已经交还。若操作受阻，请检查应用中的状态，勿强制卸载或手动删除通信文件。

## 离线自测

运行 `python3 -IB Distribution/test_release.py -v`。测试用临时假包检查归档、校验值、错误处理和两种服务状态下的 Cask 行为。签名与公证结果由测试模拟，未调用 Homebrew 或读取实际服务状态。

[Homebrew Cask 规范](https://docs.brew.sh/Cask-Cookbook) · [Apple 公证和 ZIP 分发说明](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow)
