export interface EmbeddedSummary {
  path: string
  pathDigest: string
  markedAsViewed: boolean
}

export interface EmbeddedRoute {
  basePath: string
  headOid: string
  baseOid: string
  summaries: EmbeddedSummary[]
  renderedDigests: Set<string>
  filesLimitExceeded: boolean
  /** A commit or range view's route (`pullRequestsChangesWithRangeRoute`): its files are the range's, and `headOid` its last commit. */
  range: boolean
}

/** The route of the whole diff, and the one of a commit or range view, which has the same shape. */
const ROUTE_NAMES = ['pullRequestsChangesRoute', 'pullRequestsChangesWithRangeRoute'] as const

export const EMBEDDED_SELECTOR = 'script[type="application/json"][data-target="react-app.embeddedData"]'

// Cache de 1 entrada: o observer de contexto relê a rota a cada mutação do DOM; o JSON pode ter MBs.
// Chave = identidade do nó <script> + tamanho do texto (o GitHub troca o nó ao navegar).
let cache: { script: Element; length: number; route: EmbeddedRoute | null } | null = null

export function clearEmbeddedCache(): void {
  cache = null
}

export function readEmbeddedRoute(doc: Document): EmbeddedRoute | null {
  const script = doc.querySelector(EMBEDDED_SELECTOR)
  const text = script?.textContent
  if (!script || !text) return null
  if (cache && cache.script === script && cache.length === text.length) return cache.route
  const route = parseRoute(text)
  cache = { script, length: text.length, route }
  return route
}

function parseRoute(text: string): EmbeddedRoute | null {
  let payload: any
  try {
    payload = JSON.parse(text)?.payload
  } catch {
    return null
  }
  const name = ROUTE_NAMES.find((n) => payload?.[n])
  const route = name ? payload[name] : null
  if (!route || !Array.isArray(route.diffSummaries)) return null
  const pr = route.pullRequest ?? {}
  const basePath: unknown = pr.pathName
  const range = route.comparison?.selectedRange
  const comparison = typeof range?.headOid === 'string' ? range : pr.comparison ?? {}
  if (typeof basePath !== 'string' || typeof comparison.headOid !== 'string') return null
  const summaries: EmbeddedSummary[] = []
  for (const d of route.diffSummaries) {
    if (typeof d?.path !== 'string' || typeof d?.pathDigest !== 'string') continue
    summaries.push({ path: d.path, pathDigest: d.pathDigest, markedAsViewed: d.markedAsViewed === true })
  }
  const renderedDigests = new Set<string>(
    Array.isArray(route.diffContents) ? route.diffContents.map((c: any) => c?.pathDigest).filter((x: unknown): x is string => typeof x === 'string') : [],
  )
  return {
    basePath,
    headOid: comparison.headOid,
    baseOid: typeof comparison.baseOid === 'string' ? comparison.baseOid : '',
    summaries,
    renderedDigests,
    filesLimitExceeded: route.pageLimits?.filesLimitExceeded === true,
    range: name === 'pullRequestsChangesWithRangeRoute',
  }
}

/**
 * The shape of the embedded JSON for the app's capture: keys, counts and whether the selected range is the
 * pull request's head, never a path or an oid. Tells a GitHub view whose JSON the reader does not take
 * (a commit view, a new payload) from one that has no JSON at all.
 */
export function describeEmbedded(doc: Document): Record<string, unknown> | null {
  const text = doc.querySelector(EMBEDDED_SELECTOR)?.textContent
  if (!text) return null
  let json: any
  try { json = JSON.parse(text) } catch { return { parsed: false, payloadKeys: [] } }
  const routeName = ROUTE_NAMES.find((k) => json?.payload?.[k] && typeof json.payload[k] === 'object')
  if (!routeName) return { parsed: false, payloadKeys: Object.keys(json?.payload ?? {}) }
  const route = json.payload[routeName]
  const summaries = Array.isArray(route.diffSummaries) ? route.diffSummaries : null
  const range = route.comparison?.selectedRange
  const prHead = route.pullRequest?.comparison?.headOid
  return {
    parsed: true,
    routeName,
    routeKeys: Object.keys(route),
    comparisonKeys: Object.keys(route.comparison ?? {}),
    pullRequestKeys: Object.keys(route.pullRequest ?? {}),
    summaryKeys: Object.keys(summaries?.[0] ?? {}),
    summaries: summaries?.length ?? null,
    markedAsViewed: summaries?.filter((d: any) => d?.markedAsViewed === true).length ?? null,
    selectedRange: typeof range?.headOid === 'string',
    rangeIsHead: typeof range?.headOid === 'string' ? range.headOid === prHead : null,
    filesLimitExceeded: route.pageLimits?.filesLimitExceeded === true,
  }
}
