# Ubuntu 26.04.1 для NMS-SM-RK3568

Скрипты для подготовки Ubuntu Server 26.04.1 ARM64 на плате NMS-SM-RK3568 / NMS-SM-EVM. Проект использует готовые проверенные бинарные артефакты Buildroot/Rockchip: пересобирать Buildroot пользователю не требуется.

## Быстрый запуск

1. Склонировать репозиторий и установить хостовые инструменты:

   ```bash
   sudo apt update
   sudo apt install -y git curl xz-utils util-linux e2fsprogs rsync openssl python3
   ```

2. Скачать Ubuntu base image и проверить его SHA256:

   ```bash
   ./scripts/download_ubuntu.sh
   ```

3. Скачать reference asset bundle из Releases этого репозитория и распаковать его в проект:

   ```bash
   ./scripts/install_reference_bundle.sh ~/Downloads/rk3568-ubuntu-reference-assets-v1.tar.gz
   ```

4. Собрать образы:

   ```bash
   sudo ./scripts/build_images.sh
   ```

5. Прошить eMMC (требуется установленный `xrock` и подключённая в Maskrom плата):

   ```bash
   sudo ./scripts/flash_emmc.sh
   ```

   Либо записать систему на SD-карту — Maskrom и `xrock` не нужны:

   ```bash
   sudo ./scripts/flash_sd.sh --list      # посмотреть съёмные устройства
   sudo ./scripts/flash_sd.sh /dev/sdb    # записать output/ubuntu-sd.img
   ```

Готовые образы появятся в `output/ubuntu-emmc.img` и `output/ubuntu-sd.img`.

## Разметка

Ubuntu использует **один** rootfs — A/B здесь не применяется (`SLOTS=1`).

| Раздел | Смещение | Размер | Содержимое |
| :--- | :--- | :--- | :--- |
| U-Boot | сектор 64 | — | `u-boot-rockchip.bin` |
| p1 | сектор 32768 | 64 MiB | FAT32 `BOOT`: `/boot.scr` |
| p2 | +64 MiB | 4 GiB | rootfs, ext4 `rootfs` → `/` |
| p3 | +4 GiB | 1 GiB | данные, ext4 `store`/`store_sd` → `/opt` |

Итого 5200 MiB ≈ 5.1 GiB — достаточно носителя 8 ГБ. Rootfs собирается ровно на
4 ГиБ (столько требует Ubuntu с запасом) и в раздел попадает как есть, без
растягивания. Параметры — `scripts/layout.env` (`SLOT_MIB`, `STORE_MIB`), сборка
образа — общий `scripts/mkdisk.py` (он же используется в Buildroot).

U-Boot по умолчанию берётся из reference bundle. Чтобы использовать свою сборку:

```bash
sudo UBOOT_BIN=../buildroot-external-inmys/output/images/u-boot-rockchip.bin \
    ./scripts/build_images.sh
```

## Загрузка с SD-карты

Карта самодостаточна: в образе есть U-Boot (сектор 64), `boot.scr` на `p1` и
rootfs на `p2`. Порядок опроса задаёт U-Boot переменной `boot_targets` (в
стандартной сборке Rockchip это `mmc1 mmc0 nvme scsi usb pxe dhcp spi`, где
`mmc1` — SD, `mmc0` — eMMC), поэтому при вставленной карте система стартует с
неё, даже если в eMMC записан другой образ. Фактическое значение можно
посмотреть в консоли U-Boot: `printenv boot_targets`.

USB-флешку этим же скриптом записать можно, но загрузиться с неё пока нельзя:
`boot.scr` читает ядро и DTB только с mmc-устройства.

Проверка после загрузки:

```bash
cat /proc/cmdline     # root=PARTUUID=35680002-02 — это SD (35680001 — eMMC)
findmnt / /boot/firmware /opt
```

## Что публикуется отдельно

- **Git repository:** скрипты, конфигурация и документация.
- **Reference asset bundle:** проверенные U-Boot, Rockchip loader, kernel, DTB и kernel modules. Архив публикуется в GitHub Releases, а не коммитится в Git.
- **Ubuntu base image:** скачивается отдельно официальным скриптом `download_ubuntu.sh`; контрольная сумма сверяется с официальным `SHA256SUMS`.

### Состав reference bundle

| Файл в `reference/` | Источник |
|---|---|
| `kernel/Image` | Buildroot `output/images/Image` |
| `kernel/rk3568-inmys-smarc-evm.dtb` | Buildroot `output/images/rk3568-inmys-smarc-evm.dtb` |
| `modules/6.12.61/` | Buildroot `output/target/lib/modules/6.12.61/` |
| `firmware/` | Buildroot `output/target/lib/firmware/`, если каталог существует |
| `boot/u-boot-rockchip.bin` | `rk3568-br-release/u-boot-rockchip.bin` |
| `rockchip/rk3568_ddr_1332MHz_v1.23.bin` | `rk3568-br-release/` |
| `rockchip/rk356x_usbplug_v1.17.bin` | `rk3568-br-release/` |

Из каталога `rk3568-br-release` намеренно не копируются `*.dd`, `rootfs.ext2`,
`mbr.dat` и `burn.sh`: сборка Ubuntu их не использует — разметку и `boot.scr`
формирует `scripts/mkdisk.py`. Для создания bundle сопровождающему нужен
Buildroot workspace с `output/images` и `output/target`.

Сборка reference bundle сопровождающим проекта:

```bash
./scripts/import_reference_assets.sh "$HOME/work" "$HOME/rk3568-br-release"
./scripts/create_reference_bundle.sh
```

Затем файл `dist/rk3568-ubuntu-reference-assets-v1.tar.gz` нужно загрузить в Release репозитория. Подробности и техническая документация находятся в [Wiki-странице](wiki/Ubuntu-RK3568.md).

## Структура

```text
rk3568-ubuntu26/
├── README.md
├── .gitignore
├── scripts/
│   ├── download_ubuntu.sh
│   ├── import_reference_assets.sh
│   ├── create_reference_bundle.sh
│   ├── install_reference_bundle.sh
│   ├── build_images.sh
│   ├── flash_emmc.sh
│   ├── flash_sd.sh
│   ├── mkdisk.py            # сборка образа, общий с Buildroot
│   ├── layout.env           # SLOTS=1, размеры разделов, disk ID
│   ├── boot.cmd.in          # шаблон boot.scr (A/B, Buildroot)
│   └── boot-single.cmd.in   # шаблон boot.scr (один rootfs, Ubuntu)
├── wiki/Ubuntu-RK3568.md
├── reference/       # локально распакованные эталонные бинарники, не в Git
├── inputs/ubuntu/   # Ubuntu base image, не в Git
├── work/            # временные файлы сборки, не в Git
├── output/          # готовые образы, не в Git
└── dist/            # архив reference bundle, не в Git
```

> Важно: `build_images.sh`, `flash_emmc.sh` и `flash_sd.sh` работают только с файлами внутри каталога проекта. Внешние пути нужны только сопровождающему при первоначальном создании reference bundle.
