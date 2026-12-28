#!/usr/bin/env python3
"""Isolated local-runtime study. Only starts/stops its own processes; results stay in .build."""
import argparse
import ctypes
import hashlib
import http.client
import json
import math
import os
import pathlib
import plistlib
import queue
import re
import secrets
import signal
import socket
import statistics
import struct
import subprocess
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parents[2]


def verify_model(args):
    manifest = json.loads(pathlib.Path(__file__).with_name('models.json').read_text())['models']
    name = ('mlx-' if args.backend == 'mlx' else 'gguf-') + ('e4b' if args.model_kind == 'vlm' else 'qwen')
    directory = args.model if args.backend == 'mlx' else args.model.parent
    for file in manifest[name]['files']:
        path = directory / file['name']
        if not path.is_file() or path.stat().st_size != file['size']:
            raise RuntimeError(f"missing or wrong-size pinned model file: {file['name']}")
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for chunk in iter(lambda: stream.read(8 * 1_048_576), b''):
                digest.update(chunk)
        if digest.hexdigest() != file['sha256']:
            raise RuntimeError(f"model digest mismatch: {file['name']}")
    return {'repository': manifest[name]['repository'], 'revision': manifest[name]['revision']}


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    partial = path.with_suffix('.tmp')
    partial.write_text(json.dumps(value, indent=2) + '\n')
    partial.replace(path)


def memory(pid):
    # Darwin rusage_info_v0: UUID, then ten UInt64 values. Also sample system wired
    # memory because not every Metal/driver allocation is charged to the process ledger.
    usage = ctypes.create_string_buffer(1024)
    library = ctypes.CDLL(None)
    result = library.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(0), ctypes.byref(usage))
    physical = struct.unpack_from('Q', usage, 72)[0] if result == 0 else None
    vm = subprocess.check_output(['vm_stat'], text=True)
    page = int(re.search(r'page size of (\d+)', vm)[1])
    counts = {k: int(v) for k, v in re.findall(r'^([^:\n]+):\s+(\d+)', vm, re.M)}
    swap = subprocess.check_output(['sysctl', '-n', 'vm.swapusage'], text=True)
    accelerators = plistlib.loads(subprocess.check_output(['ioreg', '-r', '-c', 'IOAccelerator', '-a']))
    graphics = [entry.get('PerformanceStatistics', {}) for entry in accelerators]
    thermal = ROOT / '.build/runtime-study/thermal-state'
    return {
        'physicalBytes': physical,
        'systemWiredBytes': counts.get('Pages wired down', 0) * page,
        'systemCompressedBytes': counts.get('Pages occupied by compressor', 0) * page,
        'availableBytes': sum(counts.get(k, 0) for k in ['Pages free', 'Pages inactive', 'Pages speculative']) * page,
        'swapUsedMiB': float(re.search(r'used = ([\d.]+)M', swap)[1]),
        'gpuInUseBytes': sum(s.get('In use system memory', 0) for s in graphics),
        'gpuAllocatedBytes': sum(s.get('Alloc system memory', 0) for s in graphics),
        'gpuDriverInUseBytes': sum(s.get('In use system memory (driver)', 0) for s in graphics),
        'thermalState': subprocess.check_output([str(thermal)], text=True).strip() if thermal.is_file() else 'unmeasured',
    }


class Monitor:
    def __init__(self, pid, baseline):
        self.pid = pid
        self.samples = [dict(baseline, physicalBytes=0, seconds=0, clockGapSeconds=0, beforeLaunch=True)]
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def run(self):
        start = time.monotonic()
        wall_start = time.time()
        while not self.stopped.is_set():
            elapsed = time.monotonic() - start
            sample = dict(seconds=elapsed, clockGapSeconds=(time.time() - wall_start) - elapsed, **memory(self.pid))
            self.samples.append(sample)
            if ((sample['physicalBytes'] or 0) > 8 * 1_073_741_824
                    or (sample['availableBytes'] < 512 * 1_048_576
                        and sample['swapUsedMiB'] - self.samples[0]['swapUsedMiB'] > 512)):
                sample['safetyStop'] = True
                os.kill(self.pid, signal.SIGTERM)
                return
            self.stopped.wait(1)

    def close(self):
        self.stopped.set()
        self.thread.join()
        return self.samples


def llama_command(args, port):
    command = [str(args.runtime), '-m', str(args.model), '--host', '127.0.0.1', '--port', str(port),
               '--api-key-file', '/dev/stdin', '--no-cors-credentials', '--cors-origins', 'http://lint.invalid',
               '--alias', 'lint-benchmark', '--jinja', '--no-skip-chat-parsing', '-ngl', '99', '-fa', 'on',
               '-c', '8192', '-np', '1', '-t', '6', '-ctk', 'q8_0', '-ctv', 'q8_0',
               '-b', str(args.batch), '-ub', str(args.ubatch), '--lazy-mode', 'on', '--cache-ram', '128',
               '--sleep-idle-seconds', str(args.idle)]
    if args.model_kind == 'vlm':
        command += ['--reasoning', 'off']
    return command


def llama_environment():
    return {k: v for k, v in os.environ.items() if k != 'LLAMA_API_KEY' and not k.startswith('LLAMA_ARG_')}


def stop_loading(args):
    if args.backend == 'llama':
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        command = llama_command(args, port)
    else:
        command = [str(args.runtime), str(args.model), args.model_kind]
    with (args.output / 'server.log').open('w') as log:
        process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=log, stderr=log, env=llama_environment())
        try:
            if args.backend == 'llama':
                process.stdin.write((secrets.token_urlsafe(32) + '\n').encode())
                process.stdin.flush()
            time.sleep(.15)
            before = (args.output / 'server.log').read_text()
            ready = 'model loaded' in before if args.backend == 'llama' else '"event":"ready"' in before
            if ready or process.poll() is not None:
                raise RuntimeError('startup probe did not stop a live process before readiness')
            start = time.monotonic()
            process.terminate()
            process.wait(timeout=5)
            return {'beforeReady': True, 'stopSeconds': time.monotonic() - start, 'exitCode': process.returncode}
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=5)
            process.stdin.close()


class Llama:
    def __init__(self, args):
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            self.port = probe.getsockname()[1]
        self.key = secrets.token_urlsafe(32)
        self.log = (args.output / 'server.log').open('w')
        command = llama_command(args, self.port)
        baseline = memory(os.getpid())
        self.process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=self.log, stderr=self.log, env=llama_environment())
        self.monitor = Monitor(self.process.pid, baseline)
        self.process.stdin.write((self.key + '\n').encode())
        self.process.stdin.close()
        start = time.monotonic()
        while time.monotonic() - start < 600:
            if self.process.poll() is not None:
                raise RuntimeError('llama-server exited; inspect isolated server.log')
            try:
                if self.get('/health')[0] == 200:
                    self.load_seconds = time.monotonic() - start
                    break
            except (OSError, http.client.HTTPException):
                pass
            time.sleep(.2)
        else:
            self.close()
            raise TimeoutError('llama-server startup')

    def get(self, path, authenticated=True, extra=None):
        connection = http.client.HTTPConnection('127.0.0.1', self.port, timeout=5)
        headers = {'Authorization': 'Bearer ' + self.key} if authenticated else {}
        headers.update(extra or {})
        connection.request('GET', path, headers=headers)
        response = connection.getresponse()
        status, body, response_headers = response.status, response.read(), dict(response.getheaders())
        connection.close()
        return status, body, response_headers

    def generate(self, request, temperature=.3, cancel=False, streaming=True):
        connection = http.client.HTTPConnection('127.0.0.1', self.port, timeout=300)
        body = {'model': 'lint-benchmark', 'stream': streaming, 'max_tokens': request['maxTokens'],
                'temperature': temperature, 'reasoning_effort': 'low',
                'messages': [{'role': 'system', 'content': request['systemPrompt']}, {'role': 'user', 'content': request['input']}]}
        if streaming:
            body['stream_options'] = {'include_usage': True}
        start = time.monotonic()
        connection.request('POST', '/v1/chat/completions', json.dumps(body),
                           {'Authorization': 'Bearer ' + self.key, 'Content-Type': 'application/json'})
        response = connection.getresponse()
        if response.status != 200:
            error = response.read().decode()
            connection.close()
            raise RuntimeError(f'HTTP {response.status}: {error[:300]}')
        output, first, usage, finished = '', None, {}, False
        if not streaming:
            value = json.loads(response.read())
            output = value['choices'][0]['message'].get('content', '')
            usage = value.get('usage', {})
            finished = value['choices'][0].get('finish_reason') is not None
        else:
            while True:
                line = response.readline()
                if not line:
                    break
                if not line.startswith(b'data: '):
                    continue
                payload = line[6:].strip()
                if payload == b'[DONE]':
                    break
                value = json.loads(payload)
                usage = value.get('usage') or usage
                for choice in value.get('choices', []):
                    text = choice.get('delta', {}).get('content') or ''
                    if text and first is None:
                        first = time.monotonic() - start
                    output += text
                    finished |= choice.get('finish_reason') is not None
                if cancel and first is not None:
                    break
        response.close()
        connection.close()
        if not cancel and not finished:
            raise RuntimeError('incomplete stream')
        return {'id': request['id'], 'seconds': time.monotonic() - start, 'firstTokenSeconds': first,
                'output': output, 'usage': usage, 'cancelled': cancel}

    def close(self):
        samples = self.monitor.close()
        if self.process.poll() is None:
            self.process.terminate()
            self.process.wait(timeout=15)
        self.log.close()
        return samples

    def cancel_non_streaming(self, request):
        connection = http.client.HTTPConnection('127.0.0.1', self.port, timeout=30)
        sent = threading.Event()
        body = {'model': 'lint-benchmark', 'stream': False, 'max_tokens': request['maxTokens'],
                'messages': [{'role': 'system', 'content': request['systemPrompt']}, {'role': 'user', 'content': request['input']}]}
        outcome = []
        def request_in_background():
            try:
                connection.request('POST', '/v1/chat/completions', json.dumps(body),
                                   {'Authorization': 'Bearer ' + self.key, 'Content-Type': 'application/json'})
                sent.set()
                response = connection.getresponse()
                response.read()
                outcome.append('completed')
            except (OSError, http.client.HTTPException):
                outcome.append('disconnected')
            finally:
                sent.set()
        thread = threading.Thread(target=request_in_background, daemon=True)
        thread.start()
        if not sent.wait(5):
            raise TimeoutError('non-streaming request did not start')
        time.sleep(.5)
        if connection.sock:
            connection.sock.shutdown(socket.SHUT_RDWR)
        connection.close()
        thread.join(5)
        if thread.is_alive() or outcome != ['disconnected']:
            raise RuntimeError('non-streaming cancellation was not observed')
        return {'transport': outcome[0]}


class MLX:
    def __init__(self, args):
        self.log = (args.output / 'server.log').open('w')
        baseline = memory(os.getpid())
        self.process = subprocess.Popen([str(args.runtime), str(args.model), args.model_kind],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.log, text=True, bufsize=1)
        self.monitor = Monitor(self.process.pid, baseline)
        self.events = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        start = time.monotonic()
        try:
            ready = self.receive()
        except Exception:
            self.monitor.close()
            if self.process.poll() is None:
                self.process.terminate()
                self.process.wait(timeout=15)
            self.log.close()
            raise
        if ready['event'] != 'ready':
            raise RuntimeError(str(ready))
        self.load_seconds = time.monotonic() - start
        self.loaded_stats = ready

    def read(self):
        for line in self.process.stdout:
            try:
                self.events.put(json.loads(line))
            except json.JSONDecodeError:
                self.events.put({'event': 'error', 'message': 'invalid JSON from model process'})
        self.events.put({'event': 'error', 'message': 'model process ended'})

    def receive(self):
        value = self.events.get(timeout=600)
        if value.get('event') == 'error':
            raise RuntimeError(str(value))
        return value

    def send(self, value):
        self.process.stdin.write(json.dumps(value) + '\n')
        self.process.stdin.flush()

    def generate(self, request, temperature=.3, cancel=False, streaming=True):
        start = time.monotonic()
        token = secrets.token_hex(8)
        self.send({'command': 'generate', 'id': token, 'systemPrompt': request['systemPrompt'],
                   'userText': request['input'], 'temperature': temperature, 'maxTokens': request['maxTokens']})
        output, first, usage, sent_cancel = '', None, {}, False
        while True:
            value = self.receive()
            if value.get('id') != token:
                raise RuntimeError('mismatched model response')
            if value['event'] == 'text':
                if value['text'] and first is None:
                    first = time.monotonic() - start
                output += value['text']
                if cancel and first is not None and not sent_cancel:
                    self.send({'command': 'cancel', 'id': token})
                    sent_cancel = True
            elif value['event'] == 'usage':
                usage = value
            elif value['event'] == 'done':
                break
        return {'id': request['id'], 'seconds': time.monotonic() - start, 'firstTokenSeconds': first,
                'output': output, 'usage': usage, 'cancelled': value.get('cancelled', False), 'memory': value}

    def reject_concurrent_generation(self, request):
        first, second = secrets.token_hex(8), secrets.token_hex(8)
        body = {'command': 'generate', 'systemPrompt': request['systemPrompt'],
                'userText': request['input'], 'maxTokens': request['maxTokens'], 'temperature': 0}
        self.send(dict(body, id=first))
        self.send(dict(body, id=second))
        rejected, cancelled, done = False, False, False
        while not done:
            value = self.events.get(timeout=300)
            if value.get('id') == second:
                rejected = value.get('event') == 'error' and value.get('message') == 'generation already active'
            elif value.get('id') == first and value['event'] == 'text' and not cancelled:
                self.send({'command': 'cancel', 'id': first})
                cancelled = True
            elif value.get('id') == first and value['event'] == 'done':
                done = True
            elif value.get('event') == 'error':
                raise RuntimeError(str(value))
        if not rejected or not cancelled:
            raise RuntimeError('single-generation gate did not reject overlapping work')
        return 'passed'

    def close(self):
        samples = self.monitor.close()
        if self.process.poll() is None:
            self.process.stdin.close()
            self.process.wait(timeout=15)
        self.log.close()
        return samples


def percentile(values, percentile):
    values = sorted(v for v in values if v is not None)
    return values[max(0, math.ceil(len(values) * percentile) - 1)] if values else None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--backend', choices=['llama', 'mlx'], required=True)
    parser.add_argument('--runtime', type=pathlib.Path, required=True)
    parser.add_argument('--model', type=pathlib.Path, required=True)
    parser.add_argument('--model-kind', choices=['llm', 'vlm'], default='vlm')
    parser.add_argument('--label', required=True)
    parser.add_argument('--phase', choices=['latency', 'soak', 'compat', 'quality', 'stop-loading'], default='latency')
    parser.add_argument('--requests', type=pathlib.Path, default=ROOT / '.build/runtime-study/requests.json')
    parser.add_argument('--output', type=pathlib.Path, required=True)
    parser.add_argument('--batch', type=int, default=512)
    parser.add_argument('--ubatch', type=int, default=256)
    parser.add_argument('--idle', type=int, default=300)
    parser.add_argument('--repeats', type=int, default=20)
    parser.add_argument('--quality-start-round', type=int, choices=range(4), default=0)
    parser.add_argument('--quality-end-round', type=int, choices=range(4), default=3)
    args = parser.parse_args()
    if args.quality_start_round > args.quality_end_round:
        parser.error('quality start round must not exceed end round')
    args.runtime, args.model, args.output = (p.resolve() for p in (args.runtime, args.model, args.output))
    args.requests = args.requests.resolve()
    args.requests.relative_to(ROOT)
    args.runtime.relative_to(ROOT)
    args.model.relative_to(ROOT)
    args.output.relative_to(ROOT / '.build')
    args.output.mkdir(parents=True, exist_ok=True)
    wake_assertion = subprocess.Popen(['caffeinate', '-i', '-w', str(os.getpid())],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pinned_model = verify_model(args)
    requests = json.loads(args.requests.read_text())
    selected = [r for r in requests if r['category'] == 'latency']
    result = {'label': args.label, 'backend': args.backend, 'phase': args.phase,
              'batch': args.batch, 'ubatch': args.ubatch, 'context': 8192, 'kvBits': 8,
              'model': pinned_model, 'results': []}
    backend = None
    try:
        if args.phase == 'stop-loading':
            result['stopLoading'] = stop_loading(args)
            return
        if args.phase == 'quality' and args.backend == 'mlx':
            # The XCTest adapter owns the model process in quality mode.
            pass
        else:
            backend = Llama(args) if args.backend == 'llama' else MLX(args)
            result['loadSeconds'] = backend.load_seconds
        if args.phase == 'quality':
            for round_number, temperature in enumerate([0, .3, .3, .3]):
                if not args.quality_start_round <= round_number <= args.quality_end_round:
                    continue
                label = f'{args.label}-t{temperature}-r{round_number}'
                environment = dict(os.environ, LINT_EVAL='1', LINT_EVAL_ENGINE=args.backend,
                                   LINT_EVAL_LABEL=label, LINT_EVAL_TEMPERATURE=str(temperature),
                                   LINT_EVAL_RUNTIME_VERSION=args.label,
                                   LINT_EVAL_MODEL=args.label)
                if backend:
                    environment.update(LINT_EVAL_URL=f'http://127.0.0.1:{backend.port}/v1', LINT_EVAL_API_KEY=backend.key)
                else:
                    environment.update(LINT_EVAL_PROCESS_BIN=str(args.runtime), LINT_EVAL_MODEL_DIR=str(args.model),
                                       LINT_EVAL_MODEL_KIND=args.model_kind)
                with (args.output / f'{label}.log').open('w') as log:
                    subprocess.run(['swift', 'test', '--skip-build', '--filter', 'WritingEvalRunTests'],
                                   cwd=ROOT, env=environment, stdout=log, stderr=subprocess.STDOUT, check=True)
                run = json.loads((ROOT / '.build/eval' / f'{label}.json').read_text())
                failures = [r for r in run['results'] if r['output'].startswith('<<request failed')]
                result['results'].append({'label': label, 'cases': len(run['results']),
                                          'failedChecks': sum(bool(r['failures']) for r in run['results']),
                                          'generationFailures': len(failures),
                                          'clockGapSeconds': abs(run['wallSeconds'] - run['awakeSeconds'])
                                          if run.get('wallSeconds') is not None else None})
                result['qualityGate'] = 'failed' if any(r['generationFailures'] for r in result['results']) else 'requires-review'
                print(label, result['results'][-1], flush=True)
                write_json(args.output / 'result.json', result)
        elif args.phase == 'compat':
            if args.backend == 'llama':
                assert backend.get('/v1/models', authenticated=False)[0] == 401
                assert backend.get('/v1/models', extra={'Origin': 'https://example.com'})[2].get('Access-Control-Allow-Origin') != 'https://example.com'
                assert 'lint-benchmark' in backend.get('/v1/models')[1].decode()
                result['authentication'] = 'passed'
                result['nonStreaming'] = backend.generate(selected[0], streaming=False)
            result['cancel'] = backend.generate(selected[-1], cancel=True)
            result['afterCancel'] = backend.generate(selected[0])
            if args.backend == 'llama':
                result['nonStreamingCancel'] = backend.cancel_non_streaming(selected[-1])
                result['afterNonStreamingCancel'] = backend.generate(selected[0])
                if result['afterNonStreamingCancel']['seconds'] > 5:
                    raise RuntimeError('non-streaming request continued to block the model after disconnect')
                deadline = time.monotonic() + args.idle + 15
                while time.monotonic() < deadline:
                    props = json.loads(backend.get('/props')[1])
                    if props.get('is_sleeping'):
                        break
                    time.sleep(1)
                else:
                    raise RuntimeError('model did not sleep while /props was polled')
                result['sleepMemory'] = memory(backend.process.pid)
                result['afterSleep'] = backend.generate(selected[0])
            else:
                result['singleGeneration'] = backend.reject_concurrent_generation(selected[-1])
                backend.send({'command': 'unload', 'id': 'unload'})
                result['unloaded'] = backend.receive()
                result['sleepMemory'] = memory(backend.process.pid)
                time.sleep(5)
                result['unloadedAfter5Seconds'] = memory(backend.process.pid)
                backend.send({'command': 'load', 'id': 'load'})
                result['reloaded'] = backend.receive()
                result['afterSleep'] = backend.generate(selected[0])
        else:
            result['firstRequest'] = backend.generate(selected[0])
            steady_start = len(backend.monitor.samples)
            workload = [selected[0]] * 100 if args.phase == 'soak' else selected * args.repeats
            for index, request in enumerate(workload):
                result['results'].append(backend.generate(request))
                if index % 10 == 0:
                    print(args.label, args.phase, index + 1, '/', len(workload), flush=True)
                    write_json(args.output / 'result.json', result)
            result['summary'] = {}
            for request in selected:
                rows = [r for r in result['results'] if r['id'] == request['id']]
                if rows:
                    result['summary'][request['id']] = {
                        'count': len(rows), 'p50': statistics.median(r['seconds'] for r in rows),
                        'p95': percentile([r['seconds'] for r in rows], .95),
                        'firstTokenP50': statistics.median(r['firstTokenSeconds'] for r in rows),
                        'firstTokenP95': percentile([r['firstTokenSeconds'] for r in rows], .95),
                    }
            if args.phase == 'soak':
                steady = [s['physicalBytes'] for s in backend.monitor.samples[steady_start:] if s['physicalBytes'] is not None]
                window = min(10, len(steady) // 2)
                if window:
                    result['soakFootprintGrowthBytes'] = statistics.median(steady[-window:]) - statistics.median(steady[:window])
    except Exception as error:
        result['error'] = str(error)
        raise
    finally:
        if backend:
            result['memorySamples'] = backend.close()
            footprints = [s['physicalBytes'] for s in result['memorySamples'] if s['physicalBytes'] is not None]
            result['peakPhysicalBytes'] = max(footprints, default=None)
            result['clockGapSeconds'] = max((abs(s.get('clockGapSeconds', 0)) for s in result['memorySamples']), default=0)
            result['validTiming'] = result['clockGapSeconds'] < 2
        write_json(args.output / 'result.json', result)
        wake_assertion.terminate()
        wake_assertion.wait()


if __name__ == '__main__':
    main()
