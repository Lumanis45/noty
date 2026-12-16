![notylinux banner](http://notylinux.ddns.net/shared/albanner.png)  
NotyLinux это дистрибутив с декларативным системным менеджером, управляемым на YAML.  
Также он использует пакетную базу debian 12, для обеспечения "стабильной" основы.    

## Немного о репозиториях
Как уже написал выше, система использует репозиторий debian 12 для amd64. Другие архитектуры, типа arm, не планирую поддерживать, хотя вы сами можете сделать себе такову сборку, просто поменяв репозитории, и описав процесс сборки.  
С точки зрения дополнительных репозиториев, тут всё круто. Поскольку их indexfile описывается при помощи YAML, что делает возможным удобный индекс безконечно количества версий одного пакета. И пакеты лежат в deb файлах, что позволяет кидать в extra репозиторий пакеты и из ubuntu/mint/pop_os и всех остальных дистрах на дебиане. А и офф. сборки софта в deb файлах, типа steam/discord/lmstudio тоже. 

## Что есть в этом репозиторие
```text
noty/
├── noty.sh          # Декларативный систем менеджер
├── noty-install.sh  # Интерактивный tui установщик внутри live-iso
├── deb2noty.py      # Транслятор для deb репозитория в YAML indexfile
├── build-live.sh    # UEFI сборщик iso образов
├── mkfat32.py       # FAT32 сборщик 
├── config.yml       # Конфиг сборки live-iso образа notylinux
└── noty.lock.yml    # Ну а это lockfile live-iso notylinux
```

## Как собрать кастомный iso notylinux
Перед сборкой, можно отредактировать noty/config.yml под себя.
Или заменить его на кастомный, с гитхаба например.

```bash
./noty/noty.sh init -r rootfs
./noty/noty.sh apply -r rootfs -c noty/config.yml
cp noty/config.yml noty/noty.lock.yml rootfs/etc/noty
```
Зависимости: `squashfs-tools`, `xorriso`, `grub-efi-amd64-bin`.
```bash
./noty/build-live.sh rootfs build
```
Ну и для теста:
```bash
# Для теста в виртуалке, требуется qemu-system-x86_64.
qemu-system-x86_64 -m 2048M -smp 2 -enable-kvm \
  -bios /usr/share/ovmf/OVMF.fd \
  -cdrom ./build/notylinux-live.iso \
  -device virtio-vga-gl \
  -netdev user,id=net0 -device virtio-net-pci,netdev=net0 \
  -display gtk,gl=on

# Для записи образа на флешку, но можно юзать Ventoy для удобства.
sudo dd if=./build/notylinux-live.iso of=/dev/sdX bs=4M status=progress conv=fsync
```
## Полезные ссылки?
- Актуальный iso: http://notylinux.ddns.net/iso/notylinux-live.iso
- Главный файловый сервер: http://notylinux.ddns.net
