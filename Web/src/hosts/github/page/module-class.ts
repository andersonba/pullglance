/**
 * The new Files UI names its classes through CSS modules, with a hash GitHub changes at will: the file header is
 * `diff-file-header__CV6GPS`, folded it also has `collapsed__6txiiR` (seen 2026-12-14); an older build wrote
 * `DiffFileHeader-module__diff-file-header__UuNN4`. A class is matched by its name, whatever hash goes with it.
 */
export function hasModuleClass(el: Element, name: string): boolean {
  return Array.from(el.classList).some((c) => c === name || c.startsWith(`${name}__`) || c.includes(`__${name}__`))
}

/** The file header in a header wrapper or a file's box, or the element itself when it is one. */
export function fileHeaderIn(root: Element): Element | null {
  if (hasModuleClass(root, 'diff-file-header')) return root
  return Array.from(root.querySelectorAll('[class*="diff-file-header"]')).find((el) => hasModuleClass(el, 'diff-file-header')) ?? null
}

/** Whether a file is folded on the page (its header says so). */
export const isCollapsedHeader = (header: Element) => hasModuleClass(header, 'collapsed')
