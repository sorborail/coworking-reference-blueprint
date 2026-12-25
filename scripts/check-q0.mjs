#!/usr/bin/env node
/**
 * Q0 gate: проверяет трассировку «работа → сценарий → правило».
 * Запуск: node scripts/check-q0.mjs
 * Код возврата 1 при нарушении обязательных правил.
 */
import fs from 'node:fs'
import path from 'node:path'

const root = process.cwd()
const specsDir = path.join(root, 'docs/specs')
const errors = []
const warnings = []

const specs = fs.readdirSync(specsDir).filter((f) => /^DS-\d+.*\.md$/.test(f)).sort()
const scenarios = new Map()
const definedBrs = new Set()
const usedBrs = new Set()

for (const file of specs) {
  const text = fs.readFileSync(path.join(specsDir, file), 'utf8')
  const lines = text.split('\n')
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]
    const header = /^\s{2}Scenario:\s+(UC-[A-Za-z0-9-]+)\s+(.+)$/.exec(line)
    if (header) {
      const [, id, title] = header
      const jtbd = /\(JTBD:\s*([^;)]+)[;)]/.exec(line)
      if (!jtbd) errors.push(`${file}:${i + 1} ${id} — нет тега (JTBD: …)`)
      if (scenarios.has(id)) errors.push(`дубль ID ${id}: ${scenarios.get(id).file} и ${file}`)
      scenarios.set(id, { file, title: title.trim(), jtbd: jtbd ? jtbd[1].trim() : null })
    }
  }
  for (const m of text.matchAll(/\*\*`(BR-[A-Za-z0-9-]+)`/g)) definedBrs.add(m[1])
  const blocks = text.split(/^\s{2}Scenario:/m).slice(1)
  for (const block of blocks) for (const m of block.matchAll(/BR-[A-Za-z0-9-]+/g)) usedBrs.add(m[0])
}

// Каталог сценариев из трассировки
const tracePath = path.join(root, 'docs/domain/traceability.md')
const catalog = new Set()
if (fs.existsSync(tracePath)) {
  const trace = fs.readFileSync(tracePath, 'utf8')
  for (const line of trace.split('\n')) {
    if (!line.trimStart().startsWith('|')) continue
    for (const m of line.matchAll(/`(UC-[A-Za-z0-9-]+)`/g)) catalog.add(m[1])
  }
} else {
  errors.push('нет docs/domain/traceability.md')
}

for (const id of scenarios.keys()) if (!catalog.has(id)) errors.push(`сценарий ${id} отсутствует в каталоге traceability.md`)
for (const id of catalog) if (!scenarios.has(id)) errors.push(`каталог содержит ${id}, но сценария нет в DS`)

// Допустимые работы — из business-context
const bcPath = path.join(root, 'docs/domain/business-context.md')
const jobs = new Set()
if (fs.existsSync(bcPath)) {
  const bc = fs.readFileSync(bcPath, 'utf8')
  for (const m of bc.matchAll(/\*\*((?:O|C|M|A|P)\d+)/g)) jobs.add(m[1])
}
for (const [id, s] of scenarios) {
  if (!s.jtbd) continue
  for (const raw of s.jtbd.split(',')) {
    const job = raw.trim()
    if (!/^(O|C|M|A|P)\d+$/.test(job)) errors.push(`${id}: неверный формат JTBD «${job}»`)
    else if (!jobs.has(job)) errors.push(`${id}: JTBD ${job} не объявлен в business-context.md`)
  }
}

for (const br of definedBrs) if (!usedBrs.has(br)) warnings.push(`правило ${br} не подтверждено ни одним сценарием`)

const byFile = new Map()
for (const s of scenarios.values()) byFile.set(s.file, (byFile.get(s.file) ?? 0) + 1)
console.log('Сценарии по спецификациям:')
for (const file of specs) console.log(`  ${file}: ${byFile.get(file) ?? 0}`)
console.log(`  всего: ${scenarios.size}, каталог: ${catalog.size}`)

if (warnings.length) {
  console.log('\nПредупреждения:')
  for (const w of warnings) console.log(`  ⚠ ${w}`)
}
if (errors.length) {
  console.log('\nОшибки:')
  for (const e of errors) console.log(`  ✖ ${e}`)
  process.exit(1)
}
console.log('\nQ0 gate: OK')
