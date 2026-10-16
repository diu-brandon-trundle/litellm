# 07 - Caching

## Was Caching bewirkt

LiteLLM kann die Response eines Completion-, Embedding- oder eines anderen unterstützten Calls speichern und diese gespeicherte Response bei einer späteren Request zurückgeben, anstatt für einen weiteren Call an den upstream Provider zu bezahlen. Es handelt sich um einen reinen Response-Cache: Er sitzt vor dem Provider-Call, nicht innerhalb des Models. Wenn es funktioniert, bemerkt der Kunde nichts außer einer schnelleren, kostenlosen Response.

Die Implementierung befindet sich in `litellm/caching/`. Die Klasse `Cache` in `litellm/caching/caching.py` ist der Einstiegspunkt: Sie baut aus der Request einen Cache-Key auf, prüft das konfigurierte Backend auf einen Hit und lässt die Request bei einem Miss zum Provider durchgehen, wobei das Ergebnis anschließend zurück ins Backend geschrieben wird. Der Proxy verdrahtet das automatisch, sobald Caching in der Config aktiviert ist; es muss pro Request nichts zusätzlich aufgerufen werden.

## Cache-Backends

Alles Folgende ist unter `litellm/caching/` implementiert und über das Feld `type` von `cache_params` auswählbar (unterstützt durch das Enum `LiteLLMCacheType` in `litellm/types/caching.py`):

| `type`-Wert | Implementierung | Was es ist |
|---|---|---|
| `local` | `in_memory_cache.py` (`InMemoryCache`) | In-process dict-artiger Cache. Standardmäßig 600s TTL, begrenzt auf 200 Items und 1MB pro Item (`MAX_SIZE_PER_ITEM_IN_MEMORY_CACHE_IN_KB`). Geht bei einem Prozess-Neustart verloren und wird nicht über Instanzen hinweg geteilt. |
| `redis` | `redis_cache.py` (`RedisCache`), wobei `redis_cluster_cache.py` (`RedisClusterCache`) transparent stattdessen verwendet wird, wenn Redis-Cluster-Startup-Nodes konfiguriert sind | Exact-Match-Cache auf Basis von Redis. Wird von jeder Proxy-Instanz geteilt, die auf dasselbe Redis zeigt. |
| `redis-semantic` | `redis_semantic_cache.py` (`RedisSemanticCache`) | Embedding-Ähnlichkeits-Cache auf Basis von Redis, unter Verwendung von RedisVLs `SemanticCache`. |
| `valkey-semantic` | `valkey_semantic_cache.py` (`ValkeySemanticCache`, eine Subklasse von `RedisSemanticCache`) | Gleiches Semantic-Cache-Verhalten wie `redis-semantic`, jedoch gegen einen Valkey-Server (den Redis-Protokoll-kompatiblen Open-Source-Fork) anstelle von Redis. |
| `qdrant-semantic` | `qdrant_semantic_cache.py` (`QdrantSemanticCache`) | Embedding-Ähnlichkeits-Cache auf Basis einer Qdrant-Vector-Collection anstelle von Redis. |
| `disk` | `disk_cache.py` (`DiskCache`), über das Package `diskcache` | Cache auf der lokalen Disk (standardmäßig `.litellm_cache`, oder `disk_cache_dir`). Übersteht Neustarts auf dieser Maschine, ist aber weiterhin pro Instanz. |
| `s3` | `s3_cache.py` (`S3Cache`) | Cached Objekte in einem S3-Bucket. |
| `gcs` | `gcs_cache.py` (`GCSCache`) | Cached Objekte in einem GCS-Bucket. |
| `azure-blob` | `azure_blob_cache.py` (`AzureBlobCache`) | Cached Objekte in einem Azure-Blob-Container. |

Es gibt außerdem `dual_cache.py` (`DualCache`), das gleichzeitig in einen In-Memory-Cache und einen Redis-Cache schreibt. Es ist keiner der auswählbaren `type`-Werte für Response-Caching, sondern interne Verdrahtung, die der Proxy an anderer Stelle nutzt (zum Beispiel für den API-Key-Auth-Cache), und liegt daher außerhalb des Umfangs der folgenden Konfiguration.

### Warum Redis für das Setup dieses Teams

Dieses Deployment betreibt den Proxy hinter AWS auf mehr als einer Instanz, weshalb `local` (In-Memory) und `disk` Caches die falsche Wahl sind: Jeder Proxy-Prozess würde seinen eigenen privaten Cache führen, und ein Hit auf einer Instanz wäre auf der nächsten immer noch ein Miss. `redis` gibt jeder Instanz in der Fleet einen gemeinsamen, externen Cache, sodass eine von einem Pod gecachte Response für alle anderen ein Hit ist, genau die Topologie, die ein Multi-Instanz-Proxy auf AWS benötigt.

## Exact-Match- vs. Semantic-Caching

`local`, `redis`, `disk`, `s3`, `gcs` und `azure-blob` sind alle Exact-Match: Der Cache-Key ist ein SHA-256-Hash (`Cache._get_hashed_cache_key` in `caching.py`) aus jedem relevanten Request-Parameter (model, messages, temperature, max_tokens und so weiter, bezogen aus `ModelParamHelper._get_all_llm_api_params()`). Ändert man ein Zeichen im Prompt oder `temperature` von `0` auf `0.2`, ist es ein anderer Key, sodass ein Cache-Hit nur bei einer byte-für-byte identischen Request auftritt. Das bedeutet auch, dass der Cache durch seine Konstruktion sicher für nicht-deterministische Sampling-Parameter ist: Er bringt eine `temperature=1`-Request niemals mit einer `temperature=0`-Request durcheinander, weil sie unterschiedlich hashen.

`redis-semantic`, `valkey-semantic` und `qdrant-semantic` sind anders: Anstelle von (oder zusätzlich zu) einem exakten Key-Match embedden sie den Prompt mit einem Embedding-Model und suchen nach einem zuvor gecachten Prompt, dessen Embedding innerhalb von `similarity_threshold` des neuen liegt. Ein `similarity_threshold` ist für alle drei erforderlich (`RedisSemanticCache.__init__` wirft einen Fehler, wenn er `None` ist) und bewegt sich auf einer Skala von 0 bis 1, wobei 1 nahezu identische Prompts erfordert und 0 fast alles als Match akzeptiert. Das ist ein echter Tradeoff: Semantic-Caching fügt dem Request-Pfad einen verpflichtenden Embedding-Call hinzu (mit eigenen Kosten und eigener Latenz, sowie einem `semantic_cache_embedding_timeout`, damit ein langsamer Embedding-Call die Request nicht blockiert), und ein zu locker gesetzter Threshold liefert eine gecachte Antwort auf einen Prompt zurück, der nur ähnlich klingt, aber eine andere Antwort erwartet. Verwenden Sie Exact-Match-Caching, außer Sie wollen gezielt umformulierte Duplikat-Prompts erfassen, und wenn Sie Semantic-Caching aktivieren, behandeln Sie `similarity_threshold` als etwas, das getunt und überwacht werden muss, statt als Set-and-forget-Wert.

Semantic-Cache-Buckets sind zudem gescoped: Standardmäßig (`semantic_cache_scope: key`) sind sie pro API-Key/Team/Org isoliert, sodass die gecachten Antworten eines Tenants niemals in die Ähnlichkeitssuche eines anderen einfließen, und `semantic_cache_scope: end_user` isoliert zusätzlich pro End User. Siehe `Cache._semantic_cache_scope_fields` in `litellm/caching/caching.py`.

## Config-Struktur: Redis-Caching aktivieren

Caching wird unter `litellm_settings` in der `config.yaml` des Proxys aktiviert. Diese Struktur wird direkt in `litellm/proxy/proxy_server.py` verwendet (der Block, der `cache` / `cache_params` verarbeitet) sowie in den Test-Fixtures unter `tests/local_testing/example_config_yaml/cache_with_params.yaml` und `tests/local_testing/test_configs/test_cloudflare_azure_with_cache_config.yaml`. Ein Redis-Beispiel:

```yaml
litellm_settings:
  cache: true
  cache_params:
    type: redis
    host: os.environ/REDIS_HOST
    port: os.environ/REDIS_PORT
    password: os.environ/REDIS_PASSWORD
    ttl: 600
    namespace: "litellm.prod"
```

Feld für Feld:

- `cache: true` schaltet Caching überhaupt erst ein. Wird es auf `false` gesetzt (oder weggelassen), bleibt Caching aus; `cache_params` wird ansonsten ignoriert (`proxy_server.py` führt für den `cache_params`-Key allein explizit keine Aktion aus).
- `cache_params.type: redis` wählt `RedisCache` als Backend aus. Lässt man `cache_params` komplett leer, wobei `type` standardmäßig auf `redis` steht, fällt der Proxy automatisch auf die Umgebungsvariablen `REDIS_HOST` / `REDIS_PORT` / `REDIS_PASSWORD` zurück.
- `host` / `port` / `password` werden direkt an den Redis-Client durchgereicht (`RedisCache.__init__` in `redis_cache.py`). Jeder Wert, der mit `os.environ/` beginnt, wird beim Boot aus der Umgebung aufgelöst, sodass Secrets wie das Passwort niemals direkt in der YAML-Datei stehen müssen.
- `ttl` ist die Standard-Time-to-Live in Sekunden, die auf jeden von dieser `Cache`-Instanz geschriebenen Cache-Eintrag angewendet wird (`self.ttl` in `Cache.__init__`, angewendet in `_add_cache_logic`). Ohne diese Angabe fällt `RedisCache` auf einen Standardwert von 60 Sekunden zurück (`BaseCache.__init__`), sofern nicht `litellm.default_redis_ttl` gesetzt ist.
- `namespace` stellt jedem gehashten Cache-Key `"<namespace>:"` voran (`Cache._add_namespace_to_cache_key`). Nützlich, um sich eine Redis-Instanz über mehrere Umgebungen hinweg (Staging vs. Prod) oder mehrere LiteLLM-Deployments zu teilen, ohne Key-Kollisionen.

Alternativ können Sie `url: os.environ/REDIS_URL` anstelle von `host`/`port`/`password` übergeben, wenn Sie einen einzelnen Connection-String bevorzugen; der zugrunde liegende Redis-Client (`litellm/_redis.py`) akzeptiert beides.

Für ein Redis-Cluster-Deployment fügen Sie `redis_startup_nodes` hinzu (oder setzen die Umgebungsvariable `REDIS_CLUSTER_NODES` auf eine JSON-Liste), und `Cache.__init__` konstruiert automatisch eine `RedisClusterCache` anstelle einer einfachen `RedisCache` - ein separater `type`-Wert ist dafür nicht nötig.

Für Semantic-Caching auf Redis fügen Sie `similarity_threshold` und optional `redis_semantic_cache_embedding_model` / `redis_semantic_cache_index_name` hinzu:

```yaml
litellm_settings:
  cache: true
  cache_params:
    type: redis-semantic
    host: os.environ/REDIS_HOST
    port: os.environ/REDIS_PORT
    password: os.environ/REDIS_PASSWORD
    similarity_threshold: 0.92
    redis_semantic_cache_embedding_model: text-embedding-ada-002
```

## Den Cache auf einem laufenden Proxy bedienen

`litellm/proxy/caching_routes.py` mountet einen `/cache`-Router mit ein paar operativen Endpoints, die es zu kennen lohnt, sobald das live auf AWS läuft:

- `GET /cache/ping` - führt einen Set/Get-Roundtrip gegen das konfigurierte Backend aus und meldet, ob die Verbindung gesund ist.
- `GET /cache/redis/info` - gibt die Redis-`INFO`-Ausgabe für die verbundene Instanz zurück.
- `POST /cache/delete` - löscht bestimmte Cache-Keys.
- `POST /cache/flushall` - leert den gesamten Cache.

## Cache-Steuerung pro Request

Einzelne Requests können das konfigurierte Cache-Verhalten überschreiben, indem sie ein `cache`-Objekt im Request-Body übergeben. Die unterstützten Felder sind das TypedDict `DynamicCacheControl` in `litellm/types/caching.py`:

| Feld | Wirkung |
|---|---|
| `ttl` | Überschreibt die Standard-TTL nur für den Cache-Write dieser Request. |
| `namespace` | Überschreibt den konfigurierten Namespace für den Cache-Key dieser Request. |
| `s-maxage` / `s-max-age` | Verwirft bei einem Lookup einen gecachten Eintrag, der älter als diese Anzahl Sekunden ist, selbst wenn er seine TTL noch nicht erreicht hat (geprüft in `Cache._get_cache_logic`). |
| `no-cache` | Überspringt das Lesen aus dem Cache für diese Request. Der Provider wird trotzdem aufgerufen, und sofern nicht zusätzlich `no-store` gesetzt ist, wird das frische Ergebnis weiterhin zurück in den Cache geschrieben. |
| `no-store` | Überspringt das Schreiben des Ergebnisses dieser Request in den Cache. Ein bestehender Cache-Hit kann weiterhin gelesen werden, sofern nicht zusätzlich `no-cache` gesetzt ist. |

Beispiel:

```bash
curl http://localhost:4000/chat/completions \
  -H "Authorization: Bearer $LITELLM_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "gpt-4o",
    "messages": [{"role": "user", "content": "hello"}],
    "cache": {"no-cache": true}
  }'
```

Es gibt außerdem eine proxy-weite Einstellung `mode: default_off` (`CacheMode` in `caching.py`), die das Standardverhalten umdreht: Damit wird nichts gecacht oder aus dem Cache gelesen, sofern die Request nicht explizit mit `"cache": {"use-cache": true}` opt-in gibt. Das Standardverhalten (`default_on`) cached jede geeignete Request ohne jegliches Opt-in.

Beachten Sie, dass dieses Per-Request-`cache`-Objekt nichts mit dem Feld `cache_control` zu tun hat, das bei einzelnen Message-Content-Blocks für Anthropic-artiges Prompt-Caching auftaucht; das ist ein Passthrough zum providereigenen Prompt-Caching-Feature, nicht zu diesem proxyseitigen Response-Cache.

## Was gecacht wird und was nicht

- Call-Typen werden über `supported_call_types` gesteuert (`DEFAULT_CACHING_SUPPORTED_CALL_TYPES` in `litellm/types/caching.py`): `completion`/`acompletion`, `embedding`/`aembedding`, `atranscription`/`transcription`, `atext_completion`/`text_completion`, `arerank`/`rerank`, `responses`/`aresponses` und `anthropic_messages`/`aanthropic_messages` werden standardmäßig alle gecacht. Schränken Sie diese Liste in `cache_params.supported_call_types` ein, wenn Sie zum Beispiel nur Embeddings gecacht haben möchten.
- Embeddings werden pro Input-Item gecacht: `Cache.add_embedding_response_to_cache` speichert jedes Embedding im Batch unter einem eigenen Key, sodass eine Batch-Request ein partieller Cache-Hit sein kann (manche Inputs werden aus dem Cache bedient, der Rest geht an den Provider).
- Auch Streaming-Responses werden gecacht, nicht übersprungen. `caching_handler.py` setzt die vollständige Response aus den eintreffenden gestreamten Chunks zusammen (`_assemble_complete_response_from_streaming_chunks`) und schreibt diese zusammengesetzte Response in den Cache. Bei einem späteren Cache-Hit für eine Request mit `stream: true` wird die gecachte (nicht gestreamte) Response wieder in einen synthetischen Stream umgewandelt (`Cache._convert_cached_stream_response` / `generate_streaming_content` in `caching.py`, was den gecachten Text in Chunks zerlegt und mit einer kleinen Verzögerung zwischen den Chunks abspielt), sodass der Client weiterhin einen Stream sieht.
- Jeder Parameter, der den Output des Models beeinflusst (Model-Name, messages/input, temperature, max_tokens und jeder andere von `ModelParamHelper` erkannte Parameter), fließt in den Cache-Key ein, sodass Requests, die sich in irgendeinem Generation-Parameter unterscheiden, einfach in unterschiedlichen Cache-Buckets landen, anstatt sich fälschlicherweise einen Cache-Eintrag zu teilen.
- Ein Cache-Read blockiert oder scheitert eine Request niemals: `Cache.get_cache` und `async_get_cache` schlucken jede Backend-Exception und geben `None` zurück, sodass ein Redis-Ausfall zu "always miss" degradiert, statt zu einem kaputten Proxy.
