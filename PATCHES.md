# PATCHES: отличия `rdp_conn/gate.py` от upstream

Upstream: `DmNep/rdp_conn`, ветка main (снимок 11.12.2026). В nocturnal-сборке изменён **один файл** — `rdpconn/gate.py`, три правки. Полная версия файла лежит рядом: `rdp_conn/gate.py`.

## 1. Allow-list туннеля: `+ *.citydrive.tech`

```python
def _tunnel_host(host: str) -> bool:
    name = host.lower().rstrip(".")
    if name in ("localhost", "127.0.0.1"):
        return True
    if name == "kodacode.ru" or name.endswith(".kodacode.ru"):
        return True
    # Городской LiteLLM/MCP-контур CityDrive: только его домены и порт по умолчанию.
    return name.endswith(".citydrive.tech")
```

Без этой правки гость отвечает `403 Forbidden` на CONNECT к litellm/mcp (`ERR_PROXY_TUNNEL` у клиента).

## 2. `MAX_STREAMS = 2` → `6`

При двух потоках keep-alive-пул OpenCode вытеснял активные стримы (в логах `поток 58 → 52`, `очередь переполнена`), запросы умирали на ~40 с.

## 3. `_WARM_S = 180.0` → `20.0`

Тёплые idle-соединения держали слоты по три минуты; 20 с — достаточно для пула, мало для голодания активных потоков.

## Рекомендация для upstream

Хардкод — ночной компромисс. Правильный вид: флаг/конфиг `--allow-suffix <домен>` (как в comconn) и env/флаги для `MAX_STREAMS`/`_WARM_S`, чтобы одна сборка жила в разных контурах. До этого момента патч-файл держать в Release-репо и применять при сборке portable-архива.

## Проверка после патча

`2-speed-probe.bat` через мост или вручную: `Invoke-WebRequest -Proxy http://127.0.0.1:8079 https://<litellm>/v1/models` должен давать HTTP-ответ litellm (401 без ключа), а не `403` с пустым телом от гостя.
