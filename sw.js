/*
 * Service worker do Comercial Pro (PWA instalável).
 *
 * Estratégia:
 * - Navegação (HTML): network-first. Online, sempre busca a versão nova
 *   do app; offline, entrega o index em cache para o app abrir.
 * - Assets com hash no nome (JS/CSS em /assets/): cache-first, pois o
 *   nome muda a cada build — nunca servem versão velha.
 * - Ícones/manifest: stale-while-revalidate.
 * - Chamadas ao Supabase (*.supabase.co) e qualquer outra origem:
 *   sempre rede, nunca cache (dados da empresa nunca ficam no SW).
 *
 * Para invalidar tudo manualmente, aumente a versão abaixo.
 */
const CACHE_VERSION = 'comercial-pro-v1'
const SHELL_CACHE = `${CACHE_VERSION}-shell`
const ASSET_CACHE = `${CACHE_VERSION}-assets`

self.addEventListener('install', (event) => {
  event.waitUntil(
    (async () => {
      const cache = await caches.open(SHELL_CACHE)
      // App shell mínimo: a página inicial (relativa ao escopo do SW,
      // ex.: /comercial-pro/) para abrir offline depois da 1ª visita.
      await cache.add(new URL('./', self.registration.scope).href)
      await self.skipWaiting()
    })(),
  )
})

self.addEventListener('activate', (event) => {
  event.waitUntil(
    (async () => {
      const keys = await caches.keys()
      await Promise.all(
        keys
          .filter((key) => !key.startsWith(CACHE_VERSION))
          .map((key) => caches.delete(key)),
      )
      await self.clients.claim()
    })(),
  )
})

self.addEventListener('fetch', (event) => {
  const { request } = event
  if (request.method !== 'GET') return

  const url = new URL(request.url)

  // Supabase e qualquer origem externa: sempre rede, sem cache.
  if (url.origin !== self.location.origin) return

  // Navegação: network-first com fallback para o shell em cache.
  if (request.mode === 'navigate') {
    event.respondWith(
      (async () => {
        try {
          const response = await fetch(request)
          const cache = await caches.open(SHELL_CACHE)
          cache.put(new URL('./', self.registration.scope).href, response.clone())
          return response
        } catch {
          const cache = await caches.open(SHELL_CACHE)
          const cached = await cache.match(
            new URL('./', self.registration.scope).href,
          )
          if (cached) return cached
          throw new Error('Offline e sem app em cache.')
        }
      })(),
    )
    return
  }

  // Assets com hash: cache-first (imutáveis por nome).
  if (url.pathname.includes('/assets/')) {
    event.respondWith(
      (async () => {
        const cache = await caches.open(ASSET_CACHE)
        const cached = await cache.match(request)
        if (cached) return cached
        const response = await fetch(request)
        if (response.ok) cache.put(request, response.clone())
        return response
      })(),
    )
    return
  }

  // Demais arquivos do próprio site (ícones, manifest, favicon):
  // stale-while-revalidate.
  event.respondWith(
    (async () => {
      const cache = await caches.open(ASSET_CACHE)
      const cached = await cache.match(request)
      const network = fetch(request)
        .then((response) => {
          if (response.ok) cache.put(request, response.clone())
          return response
        })
        .catch(() => cached)
      return cached || network
    })(),
  )
})
