<div align="center">
  <img src="App/SFTPClient/Assets.xcassets/AppIcon.appiconset/icon-256.png" width="128" height="128" alt="Closca SFTP icon">
  <h1>Closca SFTP</h1>
  <p>Dual-pane SFTP client for macOS. Native and open source.</p>
  <p>English · <a href="README.es.md">Español</a> · <a href="README.ca.md">Català</a></p>
  <p>
    <a href="https://github.com/eloyrastrero/closca-sftp/releases/latest"><img src="https://img.shields.io/github/v/release/eloyrastrero/closca-sftp?style=flat-square&label=download" alt="Latest release"></a>
    <img src="https://img.shields.io/badge/macOS-Apple%20Silicon-lightgrey?style=flat-square" alt="macOS, Apple Silicon">
    <a href="LICENSE"><img src="https://img.shields.io/github/license/eloyrastrero/closca-sftp?style=flat-square" alt="License"></a>
  </p>
</div>

![The Closca window: this Mac on the left, the server on the right, and transfers below](docs/screenshot.png)

Your Mac on one side, the server on the other. Copy files between them, compare two folders and make one match the other, edit files on the server with your own editor, and open a terminal in the folder you are in. You can keep working while transfers run.

It connects with the `ssh` that comes with macOS, so your keys, agent, `known_hosts` and the hosts in `~/.ssh/config` are the ones you already use.

> This is a beta. It has only been tested on macOS 27 with Apple silicon.

## Install

**Download.** Get the `.dmg` from [Releases](https://github.com/eloyrastrero/closca-sftp/releases/latest), open it and drag Closca to Applications.

**Or with Homebrew.**

```
brew tap eloyrastrero/closca && brew trust eloyrastrero/closca && brew install closca-sftp
```

### The first time you open it

macOS refuses to open the app because it is not notarized by Apple, which requires a paid developer account.

1. Open **System Settings > Privacy & Security**.
2. Scroll down and click **Open Anyway**.

You have to do this once for each version.

## Compare two folders

![Comparing a folder on this Mac with one on the server: each row says whether the file would be uploaded, replaced, deleted or skipped](docs/compare.png)

Open a folder on each side and press **⇧⌘D**. Closca shows what really differs: it compares size and date first, then reads the files that could still be the same. It says what it would do with each file. Choose whether to upload or download, mark what you want and accept.

`.git` and `node_modules` are left out unless you say otherwise. Nothing changes until you accept the list, and what exists only on the other side is never deleted unless you mark it. The server has no Trash: what is deleted there cannot be recovered.

## Good to know

- **SFTP only.** No FTP, FTPS, S3 or WebDAV.
- **In English, Spanish and Catalan.** It follows the language of your Mac.
- **Keyboard shortcuts** are listed in **Help > Keyboard Shortcuts**, shown for your keyboard layout.
- **Saved passwords** go to the macOS keychain. After an update, macOS asks for your Mac password once before the app can read them.
- **Your `~/.ssh/config`** is read for the host, user, port, keys, algorithms, jump servers and `ProxyCommand`. A `ProxyCommand` only runs after you have seen it and allowed it. Forwarding is ignored, and so is any other option that runs a command; the connection log says so.
- **To check a download**, compare the output of `shasum -a 256` for the `.dmg` with the value in the release notes. The same value is in the git tag annotation.

## Build

You need Xcode. Tested with Xcode 27.

```
git clone https://github.com/eloyrastrero/closca-sftp.git
cd closca-sftp
scripts/package.sh
```

The disk image is saved in `dist/`. To work on the code, open `App/SFTPClient.xcodeproj`. The engine is the Swift package in `Core/`; its tests run with `swift test`.

## Security

See [SECURITY.md](SECURITY.md) for how to report a vulnerability and what the app does and does not do.

## Contributing

Bug reports and ideas are welcome in the [issues](https://github.com/eloyrastrero/closca-sftp/issues). I'm not accepting outside code contributions for now.

## License

Copyright (C) 2026 Eloy Rastrero.

Licensed under the GNU General Public License, version 3 only (GPL-3.0-only). See [LICENSE](LICENSE). It comes with no warranty.

The name and the icon are not part of the license: a fork has to use its own, and keep the copyright notices.
