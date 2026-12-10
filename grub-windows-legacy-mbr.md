# Как вернуть Windows в меню GRUB на Legacy/MBR

[← К материалам компьютерного класса](README.md) · К выпуску 02 «Установили Astra. Куда делась Windows?»

В октябре 2026 года после установки Astra Linux рядом с Windows 10 мы потеряли пункт Windows в меню GRUB. Понадобилось заново собрать меню, убрать запрос пароля GRUB для пункта Windows и разобраться с двойной записью.

Инструкция для уже загружающейся Astra Linux и Windows на компьютере с **Legacy BIOS и таблицей разделов MBR**. Для UEFI/GPT, случая, когда Astra тоже не загружается, или ситуации, когда обнаружение не находит Windows, нужна отдельная диагностика. Здесь меняется конфигурация меню. Разделы и загрузочный сектор сохраняются.

## 1. Проверьте режим загрузки и наличие Windows

Откройте терминал в Astra и выполните:

```sh
if [ -d /sys/firmware/efi ]; then
    printf '%s\n' 'Astra загружена в UEFI'
else
    printf '%s\n' 'Каталог EFI отсутствует (ожидается Legacy BIOS)'
fi
lsblk -o NAME,TYPE,SIZE,FSTYPE,PTTYPE
sudo os-prober
```

Для этого способа каталог EFI должен отсутствовать, у диска с Windows в выводе `lsblk` должен быть тип таблицы `dos` (MBR), а `os-prober` должен однозначно находить нужную Windows с признаком `:Windows:chain`. Раздел NTFS сам по себе говорит только о файловой системе. Если команда отсутствует, Windows не обнаружена или непонятно, какой диск относится к ней, остановитесь на этом шаге.

## 2. Сохраните конфигурацию и пересоберите меню

Сделайте копии вне `/etc/grub.d`. Выполните блок в одной сессии терминала и запишите выведенный путь. Он понадобится для отката.

```sh
backup_dir=$(sudo mktemp -d /var/backups/grub-windows-legacy.XXXXXX) &&
    sudo cp -a /etc/default/grub /etc/grub.d/30_os-prober /boot/grub/grub.cfg "$backup_dir/" &&
    printf 'Резервная копия: %s\n' "$backup_dir"
```

Продолжайте после успешного копирования. Откройте `sudoedit /etc/default/grub`. Оставьте одну активную строку с этим параметром, заменив прежнее значение или добавив строку, если её нет:

```sh
GRUB_DISABLE_OS_PROBER=false
```

Эта настройка разрешает генератору меню использовать `os-prober`. [Руководство GNU GRUB](https://www.gnu.org/software/grub/manual/grub/html_node/Simple-configuration.html)

```sh
sudo update-grub &&
    sudo grub-script-check /boot/grub/grub.cfg
sudo grep -nE '^[[:space:]]*menuentry' /boot/grub/grub.cfg
```

Ожидаемый результат — пункты Astra и Windows. При ошибке сборки, ошибке синтаксиса или пропавшей записи Astra перейдите к откату до перезагрузки. При двух записях Windows сначала разберитесь с их источником по шагу 4. Если обе записи на месте, перезагрузитесь в удобное время, выберите Windows и проверьте, доходит ли она до своего экрана входа. Затем проверьте, что Astra по-прежнему запускается.

## 3. Если при выборе Windows пароль просит сам GRUB

Если Windows уже запускается как нужно, переходите к итоговой проверке. На нашем ПК пароль запрашивал GRUB, ещё до экрана входа Windows. Если политика вашей площадки разрешает запуск Windows любому пользователю за этим ПК, для её пункта можно использовать `--unrestricted`. Вход в саму Windows по-прежнему регулируется её учётными записями. [Руководство GNU GRUB об аутентификации](https://www.gnu.org/software/grub/manual/grub/html_node/Authentication-and-authorisation.html)

После пробной перезагрузки переменная `backup_dir` потеряется. Перед следующими правками снова задайте её сохранённым путём и проверьте, что в этом каталоге есть исходные файлы из шага 2.

Сначала проверьте вывод:

```sh
sudo grep -nE 'menuentry.*--class windows' /boot/grub/grub.cfg
sudo grep -n -C 4 'osprober-chain-' /etc/grub.d/30_os-prober
```

Для описанной правки сгенерированный пункт должен содержать `--class windows`, а в `30_os-prober` должен быть совпадающий блок `chain)` с `$CLASS` в строке `menuentry`. Если шаблон отличается, оставьте эту настройку как есть. В проверенном школьном случае мы меняли ветку цепочной загрузки. Ниже правка сужена до записей класса Windows, чтобы остальные системы сохранили свои настройки.

Откройте `sudoedit /etc/grub.d/30_os-prober`. В найденном блоке `chain)` вставьте непосредственно перед `cat << EOF`, который печатает строку с `osprober-chain-`:

```sh
windows_access=
case " $CLASS " in
    *" --class windows "*) windows_access=--unrestricted ;;
esac
```

В следующей строке `menuentry` замените только `$CLASS --class os` на `$CLASS $windows_access --class os`. В остальных блоках ничего менять не требуется. Пакетное обновление может заменить этот генератор, поэтому после обновления GRUB стоит проверить меню снова.

```sh
sudo sh -n /etc/grub.d/30_os-prober &&
    sudo update-grub &&
    sudo grub-script-check /boot/grub/grub.cfg
sudo grep -nE '^[[:space:]]*menuentry' /boot/grub/grub.cfg
```

Проверьте, что `--unrestricted` появился у нужного пункта Windows, а параметры остальных пунктов сохранились. При ошибке остановитесь и восстановите копию.

## 4. Если Windows появилась дважды

```sh
sudo grep -nE '^### (BEGIN|END) /etc/grub.d/|^[[:space:]]*menuentry' /boot/grub/grub.cfg
```

В октябре одна запись шла из блока `30_os-prober`, вторая — из исполняемой копии `30_os-prober.backup`. Если вывод показывает именно эти два источника, сохраните копию за пределами каталога генераторов и снимите право выполнения с её экземпляра в `/etc/grub.d`:

```sh
sudo cp -a /etc/grub.d/30_os-prober.backup "$backup_dir/" &&
    sudo chmod a-x /etc/grub.d/30_os-prober.backup &&
    sudo update-grub &&
    sudo grub-script-check /boot/grub/grub.cfg
```

Если вторая запись пришла из другого файла или относится к другой установке Windows, сначала уточните её назначение. Оставлять нужно по одной записи на каждую нужную систему.

## 5. Итоговая проверка и откат

После перезагрузки выберите Windows и дождитесь её экрана входа. Если выполняли шаг 3, GRUB должен передать управление Windows без своего запроса пароля. Затем перезагрузитесь, выберите Astra и проверьте обычный вход.

Если нужно отменить изменение, загрузитесь в Astra и подставьте ранее записанный путь вместо `/var/backups/grub-windows-legacy.XXXXXX`. Сначала убедитесь, что в этом каталоге лежат ваши исходные копии.

```sh
backup_dir=/var/backups/grub-windows-legacy.XXXXXX
sudo cp -a "$backup_dir/grub" /etc/default/grub &&
    sudo cp -a "$backup_dir/30_os-prober" /etc/grub.d/30_os-prober &&
    { ! sudo test -f "$backup_dir/30_os-prober.backup" ||
        sudo cp -a "$backup_dir/30_os-prober.backup" /etc/grub.d/30_os-prober.backup; } &&
    sudo update-grub &&
    sudo grub-script-check /boot/grub/grub.cfg
```

На школьном Legacy/MBR-пилоте подтвердили восстановление запуска Windows и устранение дублирующей записи. Правку с условием по классу Windows проверили локально на примере генератора. Её применение к конкретному ПК нужно проверить отдельно.
