import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { fileURLToPath } from 'node:url'
import { needsBuild } from './ci-scope.mjs'

test('prose, agent environment settings and ignore rules need no build', () => {
  assert.equal(needsBuild(['README.md', 'RELEASING.md', '.gitignore']), false)
  assert.equal(needsBuild(['AGENTS.md', '.codex/environments/environment.toml']), false)
})

test('the comment check runs in Changes and needs no build', () => {
  assert.equal(
    needsBuild(['scripts/check-comments.sh', 'scripts/check-comments.test.sh']),
    false,
  )
})

test('any source, workflow or script change keeps the lanes', () => {
  assert.equal(needsBuild(['README.md', 'App/MainView.swift']), true)
  assert.equal(needsBuild(['.github/workflows/ci.yml']), true)
  assert.equal(needsBuild(['scripts/ci-scope.mjs']), true)
  assert.equal(needsBuild(['editor/src/main.ts']), true)
})

test('a file the build reads keeps the lanes', () => {
  assert.equal(needsBuild(['LICENSE']), true)
})

test('an empty diff keeps the lanes', () => {
  assert.equal(needsBuild([]), true)
})

const script = fileURLToPath(new URL('./ci-scope.mjs', import.meta.url))

function scope(env) {
  const dir = mkdtempSync(join(tmpdir(), 'ci-scope-'))
  const output = join(dir, 'output')
  try {
    execFileSync(process.execPath, [script], {
      env: { PATH: process.env.PATH, GITHUB_OUTPUT: output, ...env },
    })
    return readFileSync(output, 'utf8').trim()
  } finally {
    rmSync(dir, { recursive: true })
  }
}

test('a push or a manual run keeps every lane', () => {
  assert.equal(scope({ EVENT: 'push' }), 'build=true')
  assert.equal(scope({ EVENT: 'push', BASE: 'abc', HEAD: 'def' }), 'build=true')
  assert.equal(scope({ EVENT: 'workflow_dispatch' }), 'build=true')
})
