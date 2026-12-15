import { readEmbeddedRoute, type EmbeddedRoute } from './embedded'

/**
 * Rota "viva" de um PR. O JSON embutido só vale para o PR carregado por reload: numa navegação interna
 * (Conversation → Files, lista de PRs → PR) o GitHub não o reescreve, e ele descreve outra página.
 * Nesse caso o adapter busca a página de arquivos e guarda a rota aqui, por basePath.
 * The same goes between the whole diff and a commit or range view of it (`range`): the JSON is taken only
 * for the view it describes. The fetched copy is the whole diff's, so a range view has none to fall back on.
 */
const fetched = new Map<string, EmbeddedRoute>()

export function routeFor(doc: Document, basePath: string, range = ''): EmbeddedRoute | null {
  const embedded = readEmbeddedRoute(doc)
  if (embedded && embedded.basePath === basePath && describesRange(embedded, range)) return embedded
  return range ? null : fetched.get(basePath) ?? null
}

/** The URL names the range's last commit, in full or abbreviated (`a..b`, `a...b`: `b`). */
function describesRange(route: EmbeddedRoute, range: string): boolean {
  if (!range) return !route.range
  if (!route.range) return false
  const head = range.split(/\.{2,3}/).pop()!.toLowerCase()
  const oid = route.headOid.toLowerCase()
  return head.length > 0 && (oid.startsWith(head) || head.startsWith(oid))
}

export function storeFetchedRoute(route: EmbeddedRoute): void {
  fetched.set(route.basePath, route)
}

export function hasFetchedRoute(basePath: string): boolean {
  return fetched.has(basePath)
}

export function clearFetchedRoutes(): void {
  fetched.clear()
}
