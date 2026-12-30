#!/usr/bin/env python3
"""Keep pull-request jobs on our own runners to this repository's branches.

THE RULE. In a workflow that a pull request can start, every job that does not
run on a GitHub-hosted runner carries a job-level `if:` of one of two forms:

  1. exactly the condition the other jobs use, which admits a pull request only
     when its branch is in this repository:

       github.event_name != 'pull_request' ||
       github.event.pull_request.head.repo.full_name == github.repository

  2. one that names only other events: each `||` alternative requires
     `github.event_name` to equal `push`, `schedule` or `workflow_dispatch`.

A workflow with a `pull_request_target` trigger needs form 2: form 1 compares
with `pull_request` alone, so it admits every `pull_request_target` run. The
same goes for a file with any trigger outside `GUARD_TRIGGERS`, such as
`pull_request_review`.

By default these jobs are skipped for a pull request from a fork. This saves
runs; it is not an access control.

NOT COVERED: a workflow that only `workflow_run` or `issue_comment` starts.

`${{ }}` may stand around the whole condition and nowhere else. GitHub turns
text beside the braces into a string, and a string that is not empty is always
true. The end of a line is such text, so in a block the braces need a header
that strips it (`>-` or `|-`).

WHICH RUNNERS ARE GITHUB'S. Only a plain label in one of the forms GitHub
documents, such as `ubuntu-latest`, `windows-11-arm` or `macos-15-xlarge`.
Everything else counts as our own: any other label, a list or a group, an
expression, a runner taken from a matrix, and a job that calls another workflow
(`uses:`), whose runners are not visible here.

HOW THE FILES ARE READ. By indentation, with the standard library: the lint
does not depend on a YAML package. The reader knows the block style the
workflows are written in and reports anything else as a finding, so a file it
cannot read never passes. actionlint checks the YAML itself.

`--self-test` plants faults in copies of the committed workflows and requires
each one to be reported, by file and job, and nothing else with it.
"""
import argparse
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
GUARD = ("github.event_name != 'pull_request' || "
         "github.event.pull_request.head.repo.full_name == github.repository")
# The labels of
# https://docs.github.com/en/actions/reference/runners/github-hosted-runners and
# https://docs.github.com/en/actions/reference/runners/larger-runners, with any
# version number.
HOSTED = re.compile(
    r'ubuntu-(slim|latest|\d\d\.\d\d(-arm)?)'
    r'|windows-(latest|\d{4}(-vs\d{4})?|11(-vs\d{4})?-arm)'
    r'|macos-(latest(-large|-xlarge)?|\d\d(-intel|-large|-xlarge)?)')
OTHER_EVENT = re.compile(
    r"github\.event_name == '(push|schedule|workflow_dispatch)'")
# The triggers under which form 1 says what it means.
GUARD_TRIGGERS = {'push', 'pull_request', 'schedule', 'workflow_dispatch',
                  'workflow_call', 'merge_group'}
JOB_KEY = re.compile(r'  ([A-Za-z_][A-Za-z0-9_-]*):\s*')
FIELD = re.compile(r'    ([A-Za-z_-]+):(?:\s+(.*))?')


def without_comment(text):
    """`text` up to a YAML comment: a `#` outside quotes, after a space."""
    quote = ''
    for index, char in enumerate(text):
        if quote:
            quote = '' if char == quote else quote
        elif char in '\'"':
            quote = char
        elif char == '#' and (index == 0 or text[index - 1].isspace()):
            return text[:index].rstrip()
    return text.rstrip()


def block(lines, name):
    """The top-level block `name`: its inline value and its lines, or None."""
    found = None
    for line in lines:
        head = re.match(r'''(["']?)([A-Za-z_-]+)\1:(?:\s+(.*))?$''', line)
        if head:
            if found is not None:
                break
            if head[2] == name:
                found = (without_comment(head[3] or ''), [])
        elif found is not None:
            found[1].append(line)
    return found


def triggers_of(on):
    """The trigger names of an `on:` block, or None when it cannot be read."""
    inline, body = on
    lines = [line for line in map(without_comment, body) if line.strip()]
    if inline:
        listed = re.fullmatch(r'\[(.*)\]', inline)
        names = (listed[1] if listed else inline).split(',')
        if lines:
            return None
    else:
        depth = min((len(line) - len(line.lstrip(' ')) for line in lines), default=0)
        names = [line.strip() for line in lines if line[depth] != ' ']
        items = [re.fullmatch(r'- +(.*)|([^:]+):(?: .*)?', name) for name in names]
        if not all(items):
            return None
        names = [item[1] or item[2] for item in items]
    names = [name.strip().strip('\'"') for name in names]
    if not names or not all(re.fullmatch(r'[a-z_]+', name) for name in names):
        return None
    return set(names)


def jobs_of(body):
    """({job: {field: value}}, [lines that could not be read])."""
    jobs, unread = {}, []
    fields = name = None
    for line in body:
        text = line.strip()
        depth = len(line) - len(line.lstrip(' '))
        if not text:
            # Part of a block's text; spaces alone may be, so they are kept.
            if name in ('if', 'runs-on'):
                fields[name] += '\n ' if line else '\n'
            continue
        if text.startswith('#') and name not in ('if', 'runs-on'):
            continue
        if depth <= 2:
            if text.startswith('#'):
                continue
            head = JOB_KEY.fullmatch(without_comment(line))
            fields = name = None
            if head and head[1] not in jobs:
                fields = jobs[head[1]] = {}
            else:
                unread.append(text)
        elif depth <= 4:
            field = FIELD.fullmatch(line)
            if fields is not None and field and field[1] not in fields:
                name = field[1]
                fields[name] = without_comment(field[2] or '')
            elif text.startswith('#'):
                continue
            else:
                unread.append(text)
        elif name in ('if', 'runs-on') and fields is not None:
            # A folded or literal scalar, or a nested list or group.
            fields[name] += '\n' + line.lstrip(' ')
    return jobs, unread


def expression(value):
    """The condition in an `if:` value, on one line. Braces are taken off only
    where they enclose the whole value; `findings` refuses any that are left."""
    header, _, body = value.partition('\n')
    header = re.fullmatch(r'[>|]([+-]?)', header)
    text = body.rstrip('\n') if header else value
    whole = not header or (header[1] == '-' and text == text.strip())
    text = ' '.join(text.split())
    wrapped = re.fullmatch(r'\$\{\{(.*)\}\}', text)
    return wrapped[1].strip() if wrapped and whole else text


def names_only_other_events(condition):
    if '${{' in condition or '}}' in condition:
        return False
    for alternative in condition.split('||'):
        terms = [term.strip() for term in alternative.split('&&')]
        # A cut inside a group or a string leaves one of them open, and what
        # the pieces say then is not what the condition says.
        if any(term.count('(') != term.count(')') or term.count("'") % 2
               for term in terms):
            return False
        if not any(OTHER_EVENT.fullmatch(term) for term in terms):
            return False
    return True


def findings(name, text):
    """What is wrong in the workflow `text`, one line each."""
    lines = text.splitlines()
    on, jobs_block = block(lines, 'on'), block(lines, 'jobs')
    if on is None or jobs_block is None:
        return [f'{name}: found no `on:` or no `jobs:` block']
    triggers = triggers_of(on)
    if triggers is None:
        return [f'{name}: cannot read the `on:` block']
    if not any(trigger.startswith('pull_request') for trigger in triggers):
        return []
    guard_holds = triggers <= GUARD_TRIGGERS
    jobs, unread = jobs_of(jobs_block[1])
    result = [f'{name}: cannot read this line of the jobs: {line}'
              for line in unread]
    if jobs_block[0] or not jobs:
        result.append(f'{name}: found no jobs in block style')
    for job, fields in jobs.items():
        runner = ' '.join(fields.get('runs-on', '').split())
        if HOSTED.fullmatch(runner.strip('\'"')):
            continue
        condition = expression(fields.get('if', ''))
        if condition == GUARD and guard_holds:
            continue
        if names_only_other_events(condition):
            continue
        what = 'no condition' if not condition else f'the condition: {condition}'
        result.append(f'{name}: job {job}: runs on `{runner or "a called workflow"}`'
                      f' and has {what}')
    return result


def read_workflows(directory):
    files = sorted([*directory.glob('*.yml'), *directory.glob('*.yaml')])
    return {path.name: path.read_text(encoding='utf-8') for path in files}


def self_test(workflows):
    """Problems with this check itself; empty when every plant was judged right."""
    problems = []
    guard_line = f'    if: {GUARD}\n'

    def expect(what, name, text, jobs):
        got = findings(name, text)
        heads = [f'{name}: job {job}: ' for job in jobs]
        if len(got) != len(heads) or \
                not all(line.startswith(head) for line, head in zip(got, heads)):
            problems.append(f'{what} ({name}): expected {jobs}, got {got}')

    # Each guarded job of the committed files, with its condition removed.
    guarded = 0
    for name, text in workflows.items():
        pieces = text.split(guard_line)
        for index in range(1, len(pieces)):
            guarded += 1
            job = re.findall(r'^  ([A-Za-z0-9_-]+):\s*$', pieces[index - 1], re.M)[-1]
            changed = guard_line.join(pieces[:index]) + guard_line.join(pieces[index:])
            expect('condition removed', name, changed, [job])
    if not guarded:
        problems.append('no committed job carries the condition, so nothing was planted')

    ours = '    runs-on: [self-hosted, linux, x64]\n'
    push = "github.event_name == 'push'"
    braces = '${{ ' + push + ' }}\n'
    either = "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'"

    def planted(fields, on='on:\n  push:\n  pull_request:\n'):
        return f'name: x\n{on}jobs:\n  planted:\n{fields}    steps: []\n'

    refused = {
        'a list of labels': ours,
        'a label of our own': '    runs-on: eph-linux-x64\n',
        'a runner from a matrix': '    runs-on: ${{ matrix.runner }}\n',
        'a runner from an expression': "    runs-on: ${{ fromJSON('[\"ubuntu-latest\"]') }}\n",
        'a list below the key': '    runs-on:\n      - self-hosted\n',
        'a called workflow': '    uses: ./.github/workflows/other.yml\n',
        'a condition on something else': "    if: github.actor != 'x'\n" + ours,
        'a widened condition': f'    if: {GUARD} || true\n' + ours,
        'one open alternative': "    if: github.event_name == 'push' || always()\n" + ours,
        'a negated group': "    if: ${{ !(true && github.event_name == 'push' && true) }}\n" + ours,
        'a condition in a comment': f'    # if: {GUARD}\n' + ours,
        'braces with text beside them': "    if: ${{ false }} && " + push + '\n' + ours,
        'two pairs of braces': '    if: ${{ ' + push + ' }} && ${{ ' + push + ' }}\n' + ours,
        'braces in a block that keeps its line end': '    if: |\n      ' + braces + ours,
        'braces in a folded block that keeps its line end': '    if: >\n      ' + braces + ours,
        'braces in a block that keeps every line end': '    if: |+\n      ' + braces + ours,
        'braces after an empty line': '    if: |-\n\n      ' + braces + ours,
        'braces before a trailing space': '    if: |-\n      ' + braces.replace('\n', ' \n') + ours,
        'our own macos label': '    runs-on: macos-own-pool\n',
        'our own windows label': '    runs-on: windows-ci-bare\n',
        'our own ubuntu label': '    runs-on: ubuntu-24.04-ours\n',
        'an ending of another system': '    runs-on: ubuntu-24.04-xlarge\n',
        'a condition of a step': ours + f'    env:\n      if: {GUARD}\n',
    }
    for what, fields in refused.items():
        expect(what, 'planted.yml', planted(fields), ['planted'])
    for on in ('on: pull_request\n', 'on: [push, pull_request]\n',
               '"on":\n  - pull_request\n', 'on: pull_request_target\n',
               'on: pull_request_review\n', 'on:\n  pull_request_review_comment:\n'):
        expect(f'trigger {on!r}', 'planted.yml', planted(ours, on), ['planted'])
    for other in ('pull_request_target', 'pull_request_review',
                  'pull_request_review_comment', 'workflow_run', 'issue_comment'):
        expect(f'the condition beside {other}', 'planted.yml',
               planted(guard_line + ours, f'on:\n  pull_request:\n  {other}:\n'), ['planted'])
    expect('the condition with every trigger it covers', 'planted.yml',
           planted(guard_line + ours, 'on: [push, pull_request, schedule, '
                   'workflow_dispatch, workflow_call, merge_group]\n'), [])

    accepted = {
        'the condition': guard_line + ours,
        'the condition, folded': '    if: >-\n      ' + GUARD.replace('|| ', '||\n      ') + '\n' + ours,
        'the condition in braces': '    if: ${{ ' + GUARD + ' }}\n' + ours,
        'other events only': f'    if: {either}\n' + ours,
        'another event and more': "    if: failure() && github.event_name == 'push'\n" + ours,
        'braces around the whole condition': '    if: ' + braces + ours,
        'braces in a block that strips its line end': '    if: |-\n      ' + braces + ours,
        'braces in a folded block that strips it': '    if: >-\n      ' + braces + '\n' + ours,
        'a block without braces': f'    if: |\n      {push}\n' + ours,
        'a GitHub-hosted runner': '    runs-on: ubuntu-latest  # a comment\n',
    }
    for label in ('ubuntu-slim', 'ubuntu-24.04', 'ubuntu-24.04-arm', 'windows-latest',
                  'windows-2025', 'windows-2025-vs2026', 'windows-11-arm',
                  'windows-11-vs2026-arm', 'macos-latest', 'macos-15', 'macos-15-intel',
                  'macos-latest-large', 'macos-26-xlarge'):
        accepted[f'the label {label}'] = f'    runs-on: {label}\n'
    for what, fields in accepted.items():
        expect(what, 'planted.yml', planted(fields), [])
    expect('no pull-request trigger', 'planted.yml',
           planted(ours, 'on:\n  push:  # not pull_request\n'), [])

    # A new job after the last one of a committed file.
    for name, text in workflows.items():
        if guard_line in text:
            expect('new job', name, text.rstrip('\n') + '\n\n  planted:\n' + ours, ['planted'])

    for what, text in {
            'no jobs block': 'on: pull_request\n',
            'triggers in flow style':
                'on: {pull_request: {types: [opened]}}\njobs:\n  a:\n    runs-on: x\n',
            'jobs in flow style': 'on: pull_request\njobs: {a: {runs-on: x}}\n',
            'jobs indented differently':
                'on: pull_request\njobs:\n    a:\n        runs-on: x\n'}.items():
        if not findings('planted.yml', text):
            problems.append(f'{what}: passed, although it cannot be read')
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--self-test', action='store_true',
                        help='check this check against planted faults')
    parser.add_argument('--directory', type=Path, default=ROOT / '.github/workflows')
    args = parser.parse_args()
    workflows = read_workflows(args.directory)
    if not workflows:
        print(f'FAIL: found no workflow files in {args.directory}', file=sys.stderr)
        return 1
    if args.self_test:
        problems = self_test(workflows)
        label, passed = 'FAIL: the pull-request job check misjudged a planted case:', \
            'ok: the pull-request job check reports every planted fault and no correct job'
    else:
        problems = [line for name, text in workflows.items() for line in findings(name, text)]
        label, passed = 'FAIL: a pull-request job on our own runners has no condition for it. ' \
            'Add the job-level `if:` described in scripts/check_workflow_pull_request_jobs.py:', \
            f'ok: every pull-request job on our own runners has its condition ({len(workflows)} files)'
    if problems:
        print(label, file=sys.stderr)
        for line in problems:
            print(f'      {line}', file=sys.stderr)
        return 1
    print(passed)
    return 0


if __name__ == '__main__':
    sys.exit(main())
