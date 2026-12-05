import { parse } from '@babel/parser'
import MagicString from 'magic-string'
import path from 'node:path'

const FILE_RE = /\.(jsx|tsx|js|ts|mjs)$/

const SKIP = ['loc', 'start', 'end', 'range', 'leadingComments', 'trailingComments', 'innerComments', 'extra']

function walk(node, visit, stack = []) {
  if (!node || typeof node.type !== 'string') return
  visit(node, stack)
  stack.push(node)
  for (const key of Object.keys(node)) {
    if (SKIP.includes(key)) continue
    const value = node[key]
    if (Array.isArray(value)) {
      for (const child of value) {
        if (child && typeof child.type === 'string') walk(child, visit, stack)
      }
    } else if (value && typeof value.type === 'string') {
      walk(value, visit, stack)
    }
  }
  stack.pop()
}

function nearestComponent(stack) {
  for (let i = stack.length - 1; i >= 0; i -= 1) {
    const node = stack[i]
    if (node.type === 'FunctionDeclaration' && node.id) return node.id.name
    if (node.type === 'ClassDeclaration' && node.id) return node.id.name
    if (node.type === 'VariableDeclarator' && node.id && node.id.type === 'Identifier') {
      if (node.init && /Function/.test(node.init.type)) return node.id.name
    }
  }
  return 'Anonymous'
}

export function stamp({ root = process.cwd() } = {}) {
  return {
    name: 'ui-stamp',
    apply: 'serve',
    enforce: 'pre',
    transform(code, id) {
      const clean = id.split('?')[0]
      if (!FILE_RE.test(clean)) return null
      if (clean.includes('/node_modules/')) return null
      if (clean.includes('/src/dev/')) return null
      if (!clean.startsWith(root)) return null

      const isTs = /\.tsx?$/.test(clean)
      let ast
      try {
        ast = parse(code, {
          sourceType: 'module',
          plugins: isTs ? ['jsx', 'typescript'] : ['jsx'],
          errorRecovery: true,
        })
      } catch {
        return null
      }

      const rel = path.relative(root, clean)
      const ms = new MagicString(code)
      let count = 0

      walk(ast.program, (node, stack) => {
        if (node.type !== 'JSXOpeningElement') return
        const name = node.name
        if (!name || name.type !== 'JSXIdentifier') return
        if (!/^[a-z]/.test(name.name)) return
        if (node.attributes.some((a) => a.type === 'JSXAttribute' && a.name && a.name.name === 'data-src')) return
        if (!node.loc) return

        const value = `${rel}:${node.loc.start.line}:${node.loc.start.column + 1}`
        const comp = nearestComponent(stack)
        ms.appendLeft(name.end, ` data-src="${value}" data-c="${comp}"`)
        count += 1
      })

      if (!count) return null
      return { code: ms.toString(), map: ms.generateMap({ hires: true, source: clean }) }
    },
  }
}
