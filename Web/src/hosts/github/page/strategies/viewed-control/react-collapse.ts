import type { Strategy, ViewedControl, ViewedControlLocator } from '../../concepts'
import { pageKindOf } from '../../location'
import { fileHeaderIn, isCollapsedHeader } from '../../module-class'
import { reactOwns } from './react'

/**
 * A commit or range view of a pull request (`/changes/<sha>`) has no Viewed button: GitHub keeps viewed per
 * file at the pull request's head, which a commit's diff is not. The reader still wants the files done with
 * out of the way, so there "viewed" is the header's own collapse, as on a compare: the chevron folds the
 * file, the header's `collapsed` class says so, and nothing reaches GitHub. GitHub itself opens that view with
 * the files viewed on the pull request already folded, so both read alike.
 *
 * Only on such a view: on the whole diff, folding a file is not viewing it.
 */
const CHEVRON = '.d-flex.flex-shrink-0 > button'

export const viewedControlReactCollapse: Strategy<ViewedControlLocator> = {
  id: 'viewed-control/react-collapse',
  priority: 5,
  probe: (doc) => pageKindOf(doc.location?.pathname ?? '') === 'range' && doc.querySelector(`[data-diff-header-wrapper] ${CHEVRON}`) !== null,
  create: (doc) => ({
    inHeader: (header): ViewedControl | null => {
      const fileHeader = fileHeaderIn(header)
      const el = fileHeader?.querySelector<HTMLButtonElement>(`:scope > ${CHEVRON}`)
      if (!fileHeader || !el) return null
      return { el, isViewed: () => isCollapsedHeader(fileHeader), toggle: () => el.click(), isReady: () => reactOwns(doc, el) }
    },
  }),
}
