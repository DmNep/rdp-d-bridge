# AGENT RUNBOOK: RDP-мост «ноутбук ↔ dev-сервер winrdp-1c-1a-dev»

Справка для агента (человеку тоже читай, не пугайся). Описывает **как всё запущено**, **как проверить**, **как реанимировать** и **чего НЕ делать**. Проверено боем 11.12.2026 ночью.

## 0. Топология и зачем это вообще нужно

- **Ноутбук** (здесь стоит OpenCode, в котором ты работаешь сейчас): есть интернет и корпоративный VPN (`10.77.2.29`), до litellm достучаться можно.
- **Dev-сервер** `winrdp-1c-1a-dev.citydrive.tech` (`10.110.251.4`): интернета НЕТ, litellm с него не достижим, `mcp.citydrive.tech` достижим. Админ-прав нет, `C:\Users\...` не пишется (профиль на `D:\Users\d.proskurnin`). Связь с ноутбуком только через RDP-сессию.
- Между ними разрешены лишь два канала: **RDP-буфер обмена** и **RDP-редирект диска** (`\\tsclient\D` = диск `D:` ноутбука, USB-флешка «wall»).

Из этого следует вся конструкция, состоящая из **двух независимых мостов**:

1. **Прокси-туннель для моделей** (`rdp_conn`, режим `gate`): OpenCode на сервере ходит за litellm через меня.
   `OpenCode(сервер) -> 127.0.0.1:8079 -> гость B -> буфер RDP -> dialer A(ноутбук) -> litellm`
2. **Файловый мост команд** (самописный, папка `D:\rdp-bridge\queue`): я кладу `.cmd`-команду, агент на сервере исполняет и пишет результат обратно. Для команд и файлов (8–9 МБ/с).

Эти мосты **не зависят друг от друга**: один может лежать, второй работать.

## 1. Компоненты и где лежат

| Что | Где | Роль |
|---|---|---|
| `rdp_conn` (пропатченный!) | ноутбук: `C:\Users\d.proskurnin\rdp_conn-x\rdp_conn-main` | код dialer'а (сторона A) |
| `rdp_conn` (пропатченный!) | сервер: `D:\Users\d.proskurnin\rdp_conn\rdp_conn-main` | код гостя (сторона B) |
| Файловый мост | ноутбук: `D:\rdp-bridge\` (`agent.ps1`, `send.ps1`, `queue\`) | отправитель команд + очередь |
| Агент файлового моста | сервер: запускается из `\\tsclient\D\rdp-bridge\agent.ps1` | исполнитель команд |
| OpenCode на сервере | `%APPDATA%\ai.opencode.desktop\cli\<ver>\opencode-cli.exe` | потребитель прокси 8079 |

**ВАЖНО ПРО ПАТЧ:** в `rdpconn/gate.py` (~строка 2028, `_tunnel_host`) локальные копии расширены списком разрешённых хостов: кроме `localhost/127.0.0.1` и `*.kodacode.ru` пущены `*.citydrive.tech`. **В upstream-репозитории этого патча нет.** Если развернёшь `rdp_conn` снова с GitHub — вернётся `ERR_PROXY_TUNNEL 403`. Либо чини `_tunnel_host`, либо держись локальных копий.

## 2. Запуск по порядку (полная реинсталляция)

### 2.1. Гость на сервере (сторона B) — после каждого входа в сессию
```powershell
cd D:\Users\d.proskurnin\rdp_conn\rdp_conn-main
python -m rdpconn gate listen --peer-id B
```
Окно держать открытым (или запускать скрыто с логом, см. 2.4). Умирает при **logout** из сессии (не при disconnect!).

### 2.2. Dialer на ноутбуке (сторона A) — пока живёт OpenCode, в котором ты работаешь
```powershell
cd C:\Users\d.proskurnin\rdp_conn-x\rdp_conn-main
python -m rdpconn gate dial --peer-id A
```
Это фоновый процесс моего хоста. Умирает вместе с моим OpenCode — тогда перезапусти одной командой выше.

### 2.3. Агент файлового моста на сервере
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "\\tsclient\D\rdp-bridge\agent.ps1"
```
Окно держать открытым. При отвале редиректа диска сыпет `loop error: ... \\tsclient\D\...` и **сам восстанавливается** после переподключения RDP. Но если завис на старом handle (тишина в логе при живой сессии) — окно закрыть и запустить заново.

### 2.4. Скрытый запуск гостя с логами (предпочтительно для боёвого режима)
```powershell
$dir = 'D:\Users\d.proskurnin\rdp_conn\rdp_conn-main'
$p = Start-Process -FilePath 'python' -ArgumentList '-m','rdpconn','gate','listen','--peer-id','B' `
  -WorkingDirectory $dir -WindowStyle Hidden `
  -RedirectStandardOutput 'D:\Users\d.proskurnin\rdp_conn\guest.out.log' `
  -RedirectStandardError  'D:\Users\d.proskurnin\rdp_conn\guest.err.log' -PassThru
```
Стоп: `Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -like '*rdpconn*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }`

### 2.5. Прокси-env для OpenCode на сервере (однократно, переживает рестарты сервиса)
```powershell
$cli = Join-Path ((Get-ChildItem "$env:APPDATA\ai.opencode.desktop\cli" -Directory | Sort-Object Name -Descending | Select-Object -First 1).FullName) 'opencode-cli.exe'
& $cli service set env HTTP_PROXY http://127.0.0.1:8079
& $cli service set env HTTPS_PROXY http://127.0.0.1:8079
& $cli service restart
```
(то же делает `tools\opencode-via-com.cmd` из `rdp_conn`, когда гость уже слушает 8079).

### 2.6. Отправка команд серверу от моего лица
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File D:\rdp-bridge\send.ps1 -CommandFile <файл_с_командой> -Id <уникальный-id> -TimeoutSec 90
```
Файл команды пиши **UTF-8**,preferably через here-string `@' ... '@` локально. **Осторожно с кавычками:** `$env:VAR` внутри ДВОЙНЫХ кавычек раскроется ЛОКАЛЬНО до отправки (так получился баг `alive2`). Ошибочные команды возвращаются с `EXIT:1` и stderr — это нормально, мост жив.

## 3. Как проверить, что всё живо (порядок действий агента)

1. **Гость:** на сервере `Get-NetTCPConnection -LocalPort 8079 -State Listen` (через мост, если он жив) или глазами в его окне/логе.
2. **Пара:** лог dialer'а на ноутбуке — должны появиться строки `>> tcp litellm...:443 поток N` при первом запросе; в тишине — heartbeat раз в 15 с (это норма, не поломка).
3. **Мост:** отправить `alive`-команду (2.6); ответ `WINRDP-1C-DEV` = агент жив.
4. **Сквозняк:** написать «Пинг» в удалённый OpenCode. Ответ пришлёт **минуту-две**: стриминг через буфер медленный (кадры 240 байт, задержки секунды). Тишина ≠ поломка, пока в логе dialer'а растут потоки.
5. **Туннель без OpenCode:** с сервера `Invoke-WebRequest -Proxy 'http://127.0.0.1:8079' -Uri 'https://litellm.apps.citydrive-infra.prod.citydrive.tech/v1/models' -UseBasicParsing` — ожидаем **401 от litellm** (без ключа). **403 с пустым телом = отказ гостя** (allow-list/патч), не clave litellm.

## 4. Матрица отказов (проверено Объёмом ночного боя)

| Симптом | Диагноз | Лечение |
|---|---|---|
| `ECONNREFUSED` в удалённом OpenCode | гость мёртв ИЛИ proxy-env потеряны | поднять гостя (2.1/2.4); проставить env (2.5) |
| `ERR_PROXY_TUNNEL 403` | гость отказал: нет патча `.citydrive.tech` в `_tunnel_host`, либо хост вне allow-list | проверить патч в `gate.py`; при необходимости расширить allow-list и перезаденаить гостя |
| Удалённый OpenCode молчит минутами | норм: медленный стриминг через буфер | смотреть лог dialer'а; не спамить новыми запросами (лимит потоков, слоты вытесняются с задержкой) |
| `send.ps1` таймаут, cmd лежит в `done`, `.out` нет | агент занят зависшим ребёнком предыдущей команды (часто висит `opencode-cli service ...`) | на сервере: `taskkill /F /IM opencode-cli.exe` + убить `powershell` с `*rdpbridge_<id>*` в CommandLine |
| Агент сыпет `loop error ... \\tsclient\D` | отвал редиректа диска (disconnect сессии) | переподключить RDP; агент оживёт сам; если залип — перезапустить окно агента |
| Команда на сервере не находит `C:\Users\...` | политика сервера: профиль на диске D | все пути сервера делать под `D:\Users\d.proskurnin` |
| На сервере нет `Test-NetConnection` | старый набор модулей | проверять порты через `System.Net.Sockets.TcpClient` с таймаутом |

## 5. Чего НЕ делать (наступлено уже за нас)

- **com0com / COM-пара — мёртвая ветка.** Драйвер ставится, но Windows 25H2 с политикой/VBS не пускает его (`StartService` error 577, устройства в Error). Не чинить, не менять номера портов, не ставить заново. Остатки сносятся `C:\Program Files (x86)\com0com\uninstall.exe` (от админа).
- **Не запускать два гостя/два dialer'а с одним `--peer-id`** — лавина подтверждений, обмен тонет. Ровно один конец на метку.
- **Не запускать одновременно `gate` и `tx/rx`/`coder`** — слот буфера один.
- **`--ping` меньше 10 не ставить** — живой буфер запаздывает на единицы-десятки секунд, собеседник объявится потерянным.
- **Не гонять секреты через мосты:** в туннеле нет своего шифрования (шифруется только TLS внутри), буфер чтения любой процесс сессии. Ключ litellm живёт в конфиге OpenCode и наружу не ходит — так и держать.
- **Не перезапускать gостя «на всякий случай»** во время активного запроса: потоки оборвутся.
- На сервере **нет админ-права и не будет**: всё решение спроектировано user-mode специально под это.

## 6. Быстрая шпаргалка реанимации (копипаст в сессию сервера)

```powershell
# гость
Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -like '*rdpconn*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
Start-Process -FilePath 'python' -ArgumentList '-m','rdpconn','gate','listen','--peer-id','B' -WorkingDirectory 'D:\Users\d.proskurnin\rdp_conn\rdp_conn-main' -WindowStyle Hidden -RedirectStandardOutput 'D:\Users\d.proskurnin\rdp_conn\guest.out.log' -RedirectStandardError 'D:\Users\d.proskurnin\rdp_conn\guest.err.log'
# агент моста
Start-Sleep 3
powershell -NoProfile -ExecutionPolicy Bypass -File "\\tsclient\D\rdp-bridge\agent.ps1"
```
И на ноутбуке, если мой OpenCode перезапускался: `python -m rdpconn gate dial --peer-id A` из `C:\Users\d.proskurnin\rdp_conn-x\rdp_conn-main`.

---
*Авторство схемы: Дмитрий (DmNep). Ночная сборка 11→12.12.2026: RDP-порты не пробрасываются (это COM/LPT!), клиент-клиент режется политикой, com0com не пускает ОС — в итоге буфер обмена RDP + прокси по схеме «гость без сети ↔ хост с сетью», плюс отдельный файловый мост для команд. Все грабли выше получены не теоретически.*

## Дополнение ночи 11->12.12 (батники, DENSE, хоткей, зависания)

- **Батники на диске обмена** (в сессии `\\tsclient\D\`): `1-redeploy-lite.bat` (патч gate.py + перезапуск гостя), `2-speed-probe.bat` (замер скорости через туннель), `3-channel-status.bat` (диагностика), `4-kill-rdpbridge.bat [id]` (снять зависшего ребёнка моста). Все — двойной клик, буфер обмена не нужен.
- **RDPCONN_DENSE=1** (опытный режим, на обеих сторонах сразу!): плотный алфавит ячеек (15 бит/символ) и потолки шлюза 96-544 ячеек на снимок вместо 40-58. Включается переменной окружения; на сервере проставлена на уровне User. Замеры скорости в этом режиме — впереди.
- **Хоткей `Ctrl+Alt+F9`**: гость и dialer могут стартовать с `--hotkey ctrl+alt+f9` — Combination забирает буфер обмена у человека на паузу, повторное нажатие возвращает канал. Если буфер «занят пакетами» — это штатное поведение канала, а не поломка.
- **Зависания агента моста**: команды, которые убивают и перезапускают процессы (kill+restart guest), умеют подвешивать дочерний процесс агента на минуты-десятки минут (`tune1`, `redeploy1`, `dense1`, `stop1`). Лечится: (а) ручным снятием процесса на сервере одной командой (см. раздел 6), (б) агент сам убивает дерево дочернего процесса по таймауту (`taskkill /T`, 240 с, `RDPBRIDGE_CHILD_TIMEOUT_MS`) и отвечает `exit=124`.
- **Очередь:** `send.ps1` кладёт команду через `.cmd.partial` и rename, по умолчанию ждёт 300 с. Агент переносит файл в `done` и только потом запускает. Битый base64 не исполняется. Запись `.out` и `agent.log` идёт отдельным процессом: зависший вызов к `\\tsclient` снимается по таймауту (20 с и 5 с), а не остаётся висеть.
- **Правило канала**: пока мы не работаем через rdp_conn/мост намеренно — они не запущены. Буфер обмена и очередь команд принадлежат людям, пока канал выключен.
- Серверный профиль — `D:\Users\d.proskurnin`; запись в `C:\Users\...` на сервере запрещена политикой.

## Финальный статус ночи 11->12.12 (подтверждено пользователем: «Работает»)

- **Модельный канал:** гость `gate listen --peer-id B` (guest10, DENSE, хоткей Ctrl+Alt+F9) на сервере + dialer `gate dial --peer-id A` (DENSE, хоткей) на ноутбуке. Удалённый OpenCode отвечает через туннель 8079 -> буфер -> dialer -> litellm.
- **MCP на сервере:** ходит напрямую (mcp.citydrive.tech доступен с сервера), туннель не трогает.
- **Файловый мост:** агент завис на записи лога (класс #3 зависаний); патч v3 (логи через job с таймаутом 5 с) лежит в `agent.ps1` и применится при следующем перезапуске агента (kill + `0-start-bridge-agent.bat`). До перезапуска команды мостом не ходить.
- **Скорость:** численно не замерена cleanly (замеры мешали зависания агента); qualitatively: стриминг через буфер медленный (кадры 240 байт + задержки редиректа), для рабочих диалоговприемлемо. Утренний план: перезапуск агента -> `2-speed-probe.bat` -> монитор http://127.0.0.1:8078 (rates) -> при желании `tools/bench_speed.py --bulk` для разделения латентность/пропускная способность.
- **Стоп-кран всего:** на сервере `Get-CimInstance Win32_Process -Filter "Name='python.exe'" | Where-Object { $_.CommandLine -like '*rdpconn*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }` + снять агента тем же способом по `*rdp-bridge\agent.ps1*`; на ноутбуке то же самое по `*rdpconn*`. Ничто не автоподнимается.
