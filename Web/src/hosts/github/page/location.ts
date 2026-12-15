import type { PageContext } from '@/core/model'
import { routeFor } from './route-source'

const PULL_FILES = /^(\/[^/]+\/[^/]+\/pull\/\d+)\/(files|changes)(?:\/([^/]+))?\/?$/
// O range do compare pode ter pontos, barras e caracteres codificados: `main...feat/x`, `a%2Fb...c`.
const COMPARE = /^(\/[^/]+\/[^/]+\/compare\/[^?#]+?)\/?$/

/**
 * `pull`: the pull request's whole diff, where viewed is GitHub's (server) state. `range`: the same tab on one
 * commit or a range of them (`/changes/<sha>`, `/changes/<a>..<b>`): GitHub offers no Viewed there, since
 * viewed belongs to the file at the pull request's head, so the page's own collapse stands for it and nothing
 * is saved, as on a compare. `compare`: a comparison of refs (classic UI, no Viewed).
 */
export type PageKind = 'pull' | 'range' | 'compare'

export function pageKindOf(pathname: string): PageKind | null {
  const pull = PULL_FILES.exec(pathname)
  if (pull) return pull[3] ? 'range' : 'pull'
  if (COMPARE.test(pathname)) return 'compare'
  return null
}

/** `range`: the commit or range of a range view, so that view and the whole diff are never one context. */
export function contextKey(basePath: string, headOid: string, search: string, range = '') {
  return `${basePath}${range ? '/' + range : ''}|${headOid}|${search}`
}

/** The commit or range a pull request's files page shows (`/changes/<range>`); empty on the whole diff. */
export function rangeOf(pathname: string): string {
  return PULL_FILES.exec(pathname)?.[3] ?? ''
}

export function isFilesPagePath(pathname: string): boolean {
  return pageKindOf(pathname) !== null
}

export function basePathOf(pathname: string): string | null {
  return PULL_FILES.exec(pathname)?.[1] ?? COMPARE.exec(pathname)?.[1] ?? null
}

export function readContext(loc: { pathname: string; search: string }, doc: Document): PageContext | null {
  const basePath = basePathOf(loc.pathname)
  if (!basePath) return null
  const kind = pageKindOf(loc.pathname)
  const range = rangeOf(loc.pathname)
  const route = kind === 'pull' || kind === 'range' ? routeFor(doc, basePath, range) : null
  // Sem rota deste PR (JSON ausente, ilegível ou de outra página) ou página de compare: contexto sem headOid.
  if (!route) return { key: contextKey(basePath, '', loc.search, range), basePath, headOid: '' }
  return { key: contextKey(basePath, route.headOid, loc.search, range), basePath, headOid: route.headOid }
}
