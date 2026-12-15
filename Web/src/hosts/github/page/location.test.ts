import { basePathOf, contextKey, isFilesPagePath, pageKindOf, rangeOf, readContext } from './location'
import { storeFetchedRoute } from './route-source'
import { readEmbeddedRoute } from './embedded'
import { buildFilesPageHtml, mountFilesPage } from '@@/tests/fixtures/github/build'

describe('readContext', () => {
  it('monta contexto a partir da URL e do JSON', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], basePath: '/acme/web/pull/42', headOid: 'h1' })
    const ctx = readContext({ pathname: '/acme/web/pull/42/files', search: '' }, document)
    expect(ctx).toEqual({ key: contextKey('/acme/web/pull/42', 'h1', ''), basePath: '/acme/web/pull/42', headOid: 'h1' })
  })

  it('aceita /changes, ignora outras abas e inclui search na chave', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], headOid: 'h1' })
    expect(readContext({ pathname: '/acme/web/pull/42/changes', search: '?range=a..b' }, document)?.key).toContain('?range=a..b')
    expect(readContext({ pathname: '/acme/web/pull/42', search: '' }, document)).toBeNull()
    expect(readContext({ pathname: '/acme/web/pull/42/commits', search: '' }, document)).toBeNull()
  })

  it('sem JSON legível devolve contexto degradado (headOid vazio) para o fallback por cabeçalhos', () => {
    const degraded = { key: contextKey('/acme/web/pull/42', '', '?w=1'), basePath: '/acme/web/pull/42', headOid: '' }
    mountFilesPage({ files: [{ path: 'a.ts' }], variant: 'no-embedded' })
    expect(readContext({ pathname: '/acme/web/pull/42/files', search: '?w=1' }, document)).toEqual(degraded)
    mountFilesPage({ files: [{ path: 'a.ts' }], variant: 'broken-json' })
    expect(readContext({ pathname: '/acme/web/pull/42/files', search: '?w=1' }, document)).toEqual(degraded)
    expect(readContext({ pathname: '/acme/web/pull/42/commits', search: '' }, document)).toBeNull()
  })

  it('JSON de outro PR (navegação interna) devolve contexto degradado deste PR, não null', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], basePath: '/acme/web/pull/42' })
    expect(readContext({ pathname: '/acme/web/pull/43/files', search: '' }, document)).toEqual({ key: contextKey('/acme/web/pull/43', '', ''), basePath: '/acme/web/pull/43', headOid: '' })
  })

  it('rota buscada preenche o headOid quando o JSON embutido é de outro PR', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], basePath: '/acme/web/pull/42' })
    const fetched = new DOMParser().parseFromString(buildFilesPageHtml({ files: [{ path: 'b.ts' }], basePath: '/acme/web/pull/43', headOid: 'h43' }), 'text/html')
    storeFetchedRoute(readEmbeddedRoute(fetched)!)
    expect(readContext({ pathname: '/acme/web/pull/43/files', search: '' }, document)?.headOid).toBe('h43')
  })
})

describe('commit or range view of a pull request', () => {
  it('/changes/<range> and /files/<range> are a range view of the pull request, not the full diff', () => {
    for (const p of ['/acme/web/pull/42/changes/c0ffee', '/acme/web/pull/42/changes/a1..b2', '/acme/web/pull/42/files/c0ffee/']) {
      expect(pageKindOf(p)).toBe('range'); expect(isFilesPagePath(p)).toBe(true); expect(basePathOf(p)).toBe('/acme/web/pull/42')
    }
    expect(rangeOf('/acme/web/pull/42/changes/a1..b2')).toBe('a1..b2')
    for (const p of ['/acme/web/pull/42/changes', '/acme/web/pull/42/changes/', '/acme/web/pull/42/files']) {
      expect(pageKindOf(p)).toBe('pull'); expect(rangeOf(p)).toBe('')
    }
  })

  it('the range is part of the context: the commit view and the full diff are two contexts', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], headOid: 'h-pr', range: 'c0ffee' })
    const ctx = readContext({ pathname: '/acme/web/pull/42/changes/c0ffee', search: '' }, document)
    expect(ctx).toEqual({ key: contextKey('/acme/web/pull/42', 'c0ffee', '', 'c0ffee'), basePath: '/acme/web/pull/42', headOid: 'c0ffee' })
    mountFilesPage({ files: [{ path: 'a.ts' }], headOid: 'h-pr' })
    expect(readContext({ pathname: '/acme/web/pull/42/changes', search: '' }, document)?.key).not.toBe(ctx!.key)
  })

  // GitHub does not rewrite the JSON on a navigation inside the page: the one in the document may be of
  // the other view, and taking it would keep the old view's files and marks.
  it('the JSON of the other view is not taken, either way', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], headOid: 'h-pr', range: 'c0ffee' })
    expect(readContext({ pathname: '/acme/web/pull/42/changes', search: '' }, document)?.headOid).not.toBe('c0ffee')
    expect(readContext({ pathname: '/acme/web/pull/42/changes/beef00', search: '' }, document)?.headOid).toBe('')
    mountFilesPage({ files: [{ path: 'a.ts' }], headOid: 'h-pr' })
    expect(readContext({ pathname: '/acme/web/pull/42/changes/c0ffee', search: '' }, document)).toEqual({ key: contextKey('/acme/web/pull/42', '', '', 'c0ffee'), basePath: '/acme/web/pull/42', headOid: '' })
  })
})

describe('compare', () => {
  it('reconhece /owner/repo/compare/<range> com pontos, barras, encoding e query; ignora /compare sem range', () => {
    for (const p of ['/acme/web/compare/main...feat/x', '/acme/web/compare/a%2Fb...c', '/acme/web/compare/v1.0.0...v1.0.1/']) {
      expect(pageKindOf(p)).toBe('compare'); expect(isFilesPagePath(p)).toBe(true)
    }
    expect(pageKindOf('/acme/web/compare')).toBeNull()
    expect(pageKindOf('/acme/web/compare/')).toBeNull()
    expect(pageKindOf('/acme/web/pull/42/files')).toBe('pull')
  })

  it('contexto do compare: basePath com o range, sem headOid, sem consultar o JSON embutido', () => {
    mountFilesPage({ files: [{ path: 'a.ts' }], basePath: '/acme/web/pull/42' })   // JSON de um PR na página não interfere
    const ctx = readContext({ pathname: '/acme/web/compare/main...feat/x', search: '?expand=1' }, document)
    expect(ctx).toEqual({ key: contextKey('/acme/web/compare/main...feat/x', '', '?expand=1'), basePath: '/acme/web/compare/main...feat/x', headOid: '' })
  })
})
