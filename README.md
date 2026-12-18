# gpufan

Порт/пакет для **FreeBSD**: управление вентилятором GPU (AMD) по телеметрии `gpuagent`.

Репозиторий содержит исходные скрипты и файлы FreeBSD-порта (`Makefile`, `pkg-descr`, `pkg-plist`, `files/*`).

## Компоненты

- **`gpufan`** — демон управления вентилятором: принимает UDP-телеметрию (`temp/power/load`), считает PWM (PID + сглаживание + rate limit), управляет PWM командой из конфига, отдаёт статус в UNIX-сокет.
- **`gpuagent`** — агент телеметрии AMDGPU (Perl + `FFI::Platypus` + `libdrm_amdgpu`), отправляет JSON по UDP в `gpufan`.
- **`getfan`** — CLI-клиент для чтения статуса из UNIX-сокета (`--json`, `--watch`).
- **`gpuagent.c` / `gputemp.c`** — legacy C-исходники (для справки).

## Зависимости

- FreeBSD + AMDGPU (`/dev/dri/cardN`)
- Perl 5
- `devel/p5-FFI-Platypus`
- `graphics/libdrm` (`libdrm_amdgpu.so`)

## Установка как порт (локально)

```sh
# В дереве портов (или overlay)
mkdir -p /usr/ports/sysutils/gpufan
cp -R . /usr/ports/sysutils/gpufan/
cd /usr/ports/sysutils/gpufan
make install clean
```

Либо сборка пакета:

```sh
make package
```

## Настройка

```sh
cp /usr/local/etc/gpufan.cfg.sample /usr/local/etc/gpufan.cfg
# отредактировать pwm_cmd / set_manual_cmd / датчики / сеть
```

В `/etc/rc.conf`:

```sh
sysrc gpuagent_enable=YES
sysrc gpufan_enable=YES
```

При необходимости:

```sh
sysrc gpuagent_dest=127.0.0.1
sysrc gpuagent_port=9999
sysrc gpuagent_interval=1000
```

Запуск:

```sh
service gpuagent start
service gpufan start
```

Проверка статуса:

```sh
getfan
getfan --json
getfan --watch
```

## Примечания

- `gpuagent` читает сенсоры AMDGPU через `libdrm_amdgpu` (не требует запущенного X).
- `gpufan` при потере телеметрии/ошибках переходит в fail-safe режим (по конфигу).
- Исходники изначально развёрнуты на хосте `192.168.0.10` (FreeBSD 15.1, AMD MI50).
MD

