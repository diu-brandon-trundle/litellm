# 07 - Caching

## What caching does

LiteLLM can store the response to a completion, embedding, or other supported call, and hand that stored response back on a later request instead of paying for another call to the upstream provider. This is a straight response cache: it sits in front of the provider call, not inside the model. When it works, the customer never notices anything except a faster, free response.

The implementation lives in `litellm/caching/`. The `Cache` class in `litellm/caching/caching.py` is the entry point: it builds a cache key from the request, checks the configured backend for a hit, and on a miss lets the request go through to the provider and writes the result back to the backend afterward. The proxy wires this in automatically once caching is turned on in config, there is nothing extra to call per request.

## Cache backends

Everything below is implemented under `litellm/caching/` and selectable via the `type` field of `cache_params` (backed by the `LiteLLMCacheType` enum in `litellm/types/caching.py`):

| `type` value | Implementation | What it is |
|---|---|---|
| `local` | `in_memory_cache.py` (`InMemoryCache`) | In-process dict-like cache. Default 600s TTL, capped at 200 items and 1MB per item (`MAX_SIZE_PER_ITEM_IN_MEMORY_CACHE_IN_KB`). Gone on process restart, not shared across instances. |
| `redis` | `redis_cache.py` (`RedisCache`), with `redis_cluster_cache.py` (`RedisClusterCache`) transparently used instead when Redis Cluster startup nodes are configured | Exact-match cache backed by Redis. Shared across every proxy instance that points at the same Redis. |
| `redis-semantic` | `redis_semantic_cache.py` (`RedisSemanticCache`) | Embedding-similarity cache on top of Redis, using RedisVL's `SemanticCache`. |
| `valkey-semantic` | `valkey_semantic_cache.py` (`ValkeySemanticCache`, a subclass of `RedisSemanticCache`) | Same semantic-cache behavior as `redis-semantic`, against a Valkey server (the Redis-protocol-compatible open-source fork) instead of Redis. |
| `qdrant-semantic` | `qdrant_semantic_cache.py` (`QdrantSemanticCache`) | Embedding-similarity cache backed by a Qdrant vector collection instead of Redis. |
| `disk` | `disk_cache.py` (`DiskCache`), via the `diskcache` package | Cache on local disk (`.litellm_cache` by default, or `disk_cache_dir`). Survives restarts on that machine, still per-instance. |
| `s3` | `s3_cache.py` (`S3Cache`) | Cache objects in an S3 bucket. |
| `gcs` | `gcs_cache.py` (`GCSCache`) | Cache objects in a GCS bucket. |
| `azure-blob` | `azure_blob_cache.py` (`AzureBlobCache`) | Cache objects in an Azure Blob container. |

There is also `dual_cache.py` (`DualCache`), which writes to an in-memory cache and a Redis cache at the same time. It is not one of the selectable `type` values for response caching, it is internal plumbing the proxy uses elsewhere (for example the API key auth cache), so it is out of scope for the config below.

### Why Redis for this team's setup

This deployment runs the proxy behind AWS on more than one instance, so `local` (in-memory) and `disk` caches are the wrong choice: each proxy process would keep its own private cache, and a hit on one instance would still be a miss on the next. `redis` gives every instance in the fleet a shared, external cache, so a response cached by one pod is a hit for all the others, which is exactly the topology a multi-instance proxy on AWS needs.

## Exact-match vs semantic caching

`local`, `redis`, `disk`, `s3`, `gcs`, and `azure-blob` are all exact-match: the cache key is a SHA-256 hash (`Cache._get_hashed_cache_key` in `caching.py`) of every relevant request parameter (model, messages, temperature, max_tokens, and so on, sourced from `ModelParamHelper._get_all_llm_api_params()`). Change one character in the prompt, or change `temperature` from `0` to `0.2`, and it is a different key, so a cache hit only ever happens for a byte-for-byte identical request. This also means the cache is safe by construction for non-deterministic sampling params: it never conflates a `temperature=1` request with a `temperature=0` request, because they hash differently.

`redis-semantic`, `valkey-semantic`, and `qdrant-semantic` are different: instead of (or in addition to) an exact key match, they embed the prompt with an embedding model and look for a previously cached prompt whose embedding is within `similarity_threshold` of the new one. A `similarity_threshold` is required for all three (`RedisSemanticCache.__init__` raises if it is `None`), and is on a 0 to 1 scale where 1 requires near-identical prompts and 0 accepts almost anything as a match. This is a real tradeoff: semantic caching adds a mandatory embedding call to the request path (with its own cost and latency, plus a `semantic_cache_embedding_timeout` so a slow embedding call does not block the request), and a threshold set too loose will return a cached answer to a prompt that only sounds similar but expects a different answer. Use exact-match caching unless you specifically want to catch reworded duplicate prompts, and if you do turn on semantic caching, treat `similarity_threshold` as something to tune and monitor rather than a set-and-forget value.

Semantic-cache buckets are also scoped: by default (`semantic_cache_scope: key`) they are isolated per API key/team/org so one tenant's cached answers never leak into another's similarity search, and `semantic_cache_scope: end_user` additionally isolates per end user. See `Cache._semantic_cache_scope_fields` in `litellm/caching/caching.py`.

## Config shape: enabling Redis caching

Caching is turned on under `litellm_settings` in the proxy's `config.yaml`. This shape is exercised directly in `litellm/proxy/proxy_server.py` (the `cache` / `cache_params` handling block) and in the test fixtures under `tests/local_testing/example_config_yaml/cache_with_params.yaml` and `tests/local_testing/test_configs/test_cloudflare_azure_with_cache_config.yaml`. A Redis example:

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

Field by field:

- `cache: true` turns caching on at all. Setting it to `false` (or omitting it) leaves caching off; `cache_params` is otherwise ignored (`proxy_server.py` explicitly no-ops on the `cache_params` key by itself).
- `cache_params.type: redis` selects `RedisCache` as the backend. If you leave `cache_params` empty entirely with `type` defaulting to `redis`, the proxy falls back to the `REDIS_HOST` / `REDIS_PORT` / `REDIS_PASSWORD` environment variables automatically.
- `host` / `port` / `password` are passed straight through to the Redis client (`RedisCache.__init__` in `redis_cache.py`). Any value starting with `os.environ/` is resolved from the environment at boot, so secrets like the password never need to sit in the YAML file itself.
- `ttl` is the default time-to-live, in seconds, applied to every cache entry written by this `Cache` instance (`self.ttl` in `Cache.__init__`, applied in `_add_cache_logic`). Without it, `RedisCache` falls back to a 60 second default (`BaseCache.__init__`) unless `litellm.default_redis_ttl` is set.
- `namespace` prefixes every hashed cache key with `"<namespace>:"` (`Cache._add_namespace_to_cache_key`). Useful for sharing one Redis instance across environments (staging vs prod) or multiple LiteLLM deployments without key collisions.

You can instead pass `url: os.environ/REDIS_URL` in place of `host`/`port`/`password` if you prefer a single connection string; the underlying Redis client (`litellm/_redis.py`) accepts either.

For a Redis Cluster deployment, add `redis_startup_nodes` (or set the `REDIS_CLUSTER_NODES` env var to a JSON list) and `Cache.__init__` will construct a `RedisClusterCache` instead of a plain `RedisCache` automatically, no separate `type` value needed.

For semantic caching on Redis, add `similarity_threshold` and, optionally, `redis_semantic_cache_embedding_model` / `redis_semantic_cache_index_name`:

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

## Operating the cache on a running proxy

`litellm/proxy/caching_routes.py` mounts a `/cache` router with a few operational endpoints worth knowing about once this is live on AWS:

- `GET /cache/ping` - round-trips a set/get against the configured backend and reports whether the connection is healthy.
- `GET /cache/redis/info` - returns Redis `INFO` output for the connected instance.
- `POST /cache/delete` - deletes specific cache keys.
- `POST /cache/flushall` - flushes the entire cache.

## Per-request cache control

Individual requests can override the configured cache behavior by passing a `cache` object in the request body. The supported fields are the `DynamicCacheControl` TypedDict in `litellm/types/caching.py`:

| Field | Effect |
|---|---|
| `ttl` | Overrides the default TTL for this request's cache write only. |
| `namespace` | Overrides the configured namespace for this request's cache key. |
| `s-maxage` / `s-max-age` | On a lookup, rejects a cached entry older than this many seconds even though it hasn't hit its TTL yet (checked in `Cache._get_cache_logic`). |
| `no-cache` | Skip reading from the cache for this request. It still calls the provider and, unless `no-store` is also set, still writes the fresh result back to the cache. |
| `no-store` | Skip writing this request's result to the cache. It can still read an existing cache hit unless `no-cache` is also set. |

Example:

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

There is also a proxy-wide `mode: default_off` setting (`CacheMode` in `caching.py`) that flips the default the other way: with it, nothing is cached or read from cache unless the request explicitly opts in with `"cache": {"use-cache": true}`. Default behavior (`default_on`) caches every eligible request without any opt-in.

Note that this per-request `cache` object is unrelated to the `cache_control` field seen on individual message content blocks for Anthropic-style prompt caching; that is a passthrough to the provider's own prompt-caching feature, not this proxy-side response cache.

## What does and doesn't get cached

- Call types are gated by `supported_call_types` (`DEFAULT_CACHING_SUPPORTED_CALL_TYPES` in `litellm/types/caching.py`): `completion`/`acompletion`, `embedding`/`aembedding`, `atranscription`/`transcription`, `atext_completion`/`text_completion`, `arerank`/`rerank`, `responses`/`aresponses`, and `anthropic_messages`/`aanthropic_messages` are all cached by default. Restrict this list in `cache_params.supported_call_types` if you only want, say, embeddings cached.
- Embeddings are cached per input item: `Cache.add_embedding_response_to_cache` stores each embedding in the batch under its own key, and a batch request can be a partial cache hit (some inputs served from cache, the rest sent to the provider).
- Streaming responses are cached too, not skipped. `caching_handler.py` reassembles the full response from the streamed chunks as they arrive (`_assemble_complete_response_from_streaming_chunks`) and writes that assembled response to the cache. On a later cache hit for a request with `stream: true`, the cached (non-streamed) response is converted back into a synthetic stream (`Cache._convert_cached_stream_response` / `generate_streaming_content` in `caching.py`, which chunks the cached text and replays it with a small delay between chunks) so the client still sees a stream.
- Every parameter that affects the model's output (model name, messages/input, temperature, max_tokens, and every other `ModelParamHelper`-recognized param) is folded into the cache key, so requests that differ in any generation parameter simply land in different cache buckets rather than sharing a cache entry incorrectly.
- A cache read never blocks or fails a request: `Cache.get_cache` and `async_get_cache` swallow any backend exception and return `None`, so a Redis outage degrades to "always miss," not a broken proxy.
