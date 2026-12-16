# HalflingSwap

Human68k の起動ディスク（XDF）を、[Halfling68k](https://github.com/yunkya2/halfling68k)
（yunkya2 さん作の Human 互換 OS）に差し替えたディスクイメージへ変換するツール。

## 変換の内容

入力: 標準 2HD の XDF（1,261,568 バイト）、ルートに `HUMAN.SYS` と `COMMAND.X` があるもの

- セクタ 0 を Halfling のブートセクタ（`sys/boot.bin`）に差し替え
- `HUMAN.SYS` と `COMMAND.X` を削除
- `HALFLING.SYS`（`sys/halfling.bin`、Halfling 0.2 リリースの公式バイナリ）を
  先頭クラスタから連続配置で追加
  （Halfling のブートセクタは「連続配置前提でファイル長分読む」方式のため）
- それ以外のファイル・ディレクトリは、名前（Human68k の 18.3 拡張名含む）・
  属性・タイムスタンプを保ったままバイト単位でそのまま移行
- イメージは Halfling 純正 `mkxdf.py` と同じ FAT12 レイアウト
  （予約 1 セクタ、FAT 2 本 × 2 セクタ、ルート 192 エントリ、1024 バイト/セクタ）
  で再構築する

## CONFIG.SYS の警告

変換元の `CONFIG.SYS` に、Halfling68k では動作しない項目があれば、変換後に
警告として列挙する（Mac アプリではログ欄、コマンドライン版では標準出力）。
変換そのものは変わらず、CONFIG.SYS もファイルとしてそのまま残る。

- `DEVICE=` は行ごとにドライバ名付きで警告する（読み込まれない）
- `EXCONFIG=` / `PROGRAM=` は「実行されません」、`ENVSET=` / `SHELL=` は
  専用の文面、その他の項目（FILES / BUFFERS / TITLE / KEY / USKCG / BELL 等）は
  「無視されます」と警告する
- 行の照合は Human68k 自身のパーサに合わせている：キーワードは行頭から
  （インデントした行は Human でも無視されるので警告しない）、大文字小文字は
  不問、`=` が必須

## 制限・注意

- ファイルとして存在しないデータ（コピーガード等の生セクタ依存）は保持されない
- `CONFIG.SYS` はファイルとしては残るが、Halfling は CONFIG.SYS を読まないので
  `.SYS` デバイスドライバは読み込まれない（当面の割り切り。ドライバを組みたい
  プログラムは `.X` 形式で AUTOEXEC から実行するタイプなら動く場合がある）
- `AUTOEXEC.BAT` は Halfling も起動時に実行する。ただしバッチの対応範囲は
  Halfling 側の仕様どおり（`%0`〜`%9`、`ECHO`、`REM`、`PAUSE`、`@`、ネスト 4 段まで）
- アプリ側の動作は Halfling の DOS コール互換範囲に依存する
  （リポジトリの `COMPATIBILITY.md` 参照）
- 8.3 を超えるファイル名は Halfling では先頭 8+3 文字で判定される

## Mac アプリ（ドラッグ＆ドロップ）

配布済み DMG は [Releases](https://github.com/YosAwed/HalflingSwap/releases) からダウンロードできる。
現在の DMG は Apple Silicon（arm64）向け。DMG を開き、アプリを
`Applications` にドラッグ＆ドロップしてインストールする。
Developer ID 署名・Apple の公証は行っていない。

ソースからビルドする場合は、このリポジトリ全体を Mac に配置し、
`app/build.command` をダブルクリック
（要 Xcode Command Line Tools。中身は `swiftc` で `HalflingSwap.swift` を
ビルドして `HalflingSwap.app` を組み立てるだけ）。

- ウィンドウへ XDF をドロップ、アプリのアイコンへドロップ、
  「ファイルを開く…」のいずれでも変換できる
- 出力は入力と同じフォルダに `<名前>_halfling.xdf`（同名があれば上書き確認）
- `boot.bin` / `halfling.bin` はアプリ内に同梱される

### DMG パッケージ

ビルド後に `app/package.command` をダブルクリックすると、既存のアプリから
`dist/HalflingSwap.dmg` を作成する（再コンパイルはしない）。
Finder の操作許可を求められた場合は許可する。

DMG をダブルクリックするとインストール用ウィンドウが開く。
`HalflingSwap.app` を右側の `Applications` にドラッグ＆ドロップし、
コピー後にディスクを取り出して、アプリケーションフォルダから起動する。

## コマンドライン版（検証済みの参照実装）

```
python3 halfling_swap.py INPUT.xdf [OUTPUT.xdf]
```

Mac アプリの Swift 実装は、この Python 版とバイト単位で同じ変換をする
（FAINTG_BOOT.XDF / TENGO.XDF / HUMAN302.XDF で全ファイル一致を検証済み）。

## 同梱物とライセンス

- `sys/boot.bin`, `sys/halfling.bin`: Halfling68k 0.2 リリースの公式バイナリ
  （MIT ライセンス、FatFs R0.15 を含む。`sys/LICENSE` 参照）
