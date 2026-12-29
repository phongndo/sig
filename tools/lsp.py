"""Smoke-test the quality shell's language servers against isolated copies of Sig files."""

import argparse
import asyncio
import contextlib
import json
import os
import shutil
import signal
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TIMEOUT = 15
SERVERS = {
    "odin": ("ols", "odin", "src/wire/wire.odin"),
    "lua": ("lua-language-server", "lua", "src/config/blocks.lua"),
    "python": ("ruff server", "python", "tools/bundle.py"),
    "nix": ("nil", "nix", "nix/lua.nix"),
    "bash": ("bash-language-server start", "shellscript", ".envrc"),
    "just": ("just-lsp", "just", "justfile"),
    "markdown": ("marksman server", "markdown", "README.md"),
    "json": ("vscode-json-language-server --stdio", "json", "src/mcp/tools.json"),
    "yaml": ("yaml-language-server --stdio", "yaml", ".github/workflows/windows.yml"),
}
CONFIG = {
    "python": "ruff.toml",
    "lua": ".stylua.toml",
    "json": ".prettierrc.json",
    "yaml": ".prettierrc.json",
}
# Actionlint validates workflows locally. Keep schema catalogs out of the probe.
SETTINGS = {
    "yaml": {"schemaStore": {"enable": False}, "kubernetesCRDStore": {"enable": False}},
}


class Client:
    def __init__(self, process, workspace, document):
        self.process = process
        self.folders = [{"uri": workspace.as_uri(), "name": "sig"}]
        self.document = {"uri": document.as_uri()}
        self.sequence = 0
        self.stage = "startup"
        self.errors = self.diagnostics = 0
        self.first_error = None

    async def send(self, **message):
        body = json.dumps({"jsonrpc": "2.0", **message}).encode()
        self.process.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        await self.process.stdin.drain()

    async def receive(self):
        pipe = self.process.stdout
        header = await pipe.readuntil(b"\r\n\r\n")
        lengths = [
            int(line.partition(b":")[2])
            for line in header.splitlines()
            if line.partition(b":")[0].lower() == b"content-length"
        ]
        if len(lengths) != 1 or not 0 < lengths[0] <= 8 << 20:
            raise ValueError("invalid LSP message length")
        message = json.loads(await pipe.readexactly(lengths[0]))
        if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
            raise ValueError("invalid JSON-RPC response")
        return message

    def record(self, diagnostics):
        # didClose may clear diagnostics. Keep any actual error for the report.
        if not isinstance(diagnostics, list) or any(not isinstance(d, dict) for d in diagnostics):
            raise ValueError("invalid diagnostics")
        self.diagnostics = max(self.diagnostics, len(diagnostics))
        errors = [item for item in diagnostics if item.get("severity") == 1]
        self.errors = max(self.errors, len(errors))
        if errors and self.first_error is None:
            first = errors[0]
            line = first["range"]["start"]["line"] + 1
            self.first_error = f"line {line} · {first['message'][:240]!r}"

    async def handle(self, message):
        method = message["method"]
        params = message.get("params") or {}
        if "id" not in message:
            if (
                method == "textDocument/publishDiagnostics"
                and params.get("uri") == self.document["uri"]
            ):
                self.record(params["diagnostics"])
            return
        # Give configuration defaults and acknowledge registration. Never
        # open other documents, apply edits or execute a server command.
        if method == "workspace/configuration":
            result = [SETTINGS.get(item.get("section")) for item in params["items"]]
        elif method == "workspace/workspaceFolders":
            result = self.folders
        elif method in {
            "client/registerCapability",
            "client/unregisterCapability",
            "window/workDoneProgress/create",
            "window/showMessageRequest",
            "workspace/diagnostic/refresh",
            "workspace/semanticTokens/refresh",
        }:
            result = None
        else:
            await self.send(
                id=message["id"],
                error={"code": -32601, "message": "Unsupported client request"},
            )
            return
        await self.send(id=message["id"], result=result)

    async def request(self, method, **params):
        self.stage = method
        self.sequence += 1
        if params:
            await self.send(id=self.sequence, method=method, params=params)
        else:
            await self.send(id=self.sequence, method=method)
        while True:
            message = await self.receive()
            if "method" in message:
                await self.handle(message)
                continue
            if message.get("id") != self.sequence:
                raise ValueError("unexpected response ID")
            if "error" in message:
                raise ValueError(f"server error {message['error']['code']}")
            return message["result"]

    async def probe(self, language, text):
        init = await self.request(
            "initialize",
            processId=os.getpid(),
            rootUri=self.folders[0]["uri"],
            workspaceFolders=self.folders,
            capabilities={
                "workspace": {"configuration": True, "workspaceFolders": True},
                "textDocument": {"publishDiagnostics": {}, "diagnostic": {}},
            },
        )
        caps = init["capabilities"]
        if not isinstance(caps, dict) or not caps.get("textDocumentSync"):
            raise ValueError("no document synchronization")
        await self.send(method="initialized", params={})
        opened = dict(self.document, languageId=language, version=1, text=text)
        await self.send(method="textDocument/didOpen", params={"textDocument": opened})
        # A successful request after didOpen checks more than process startup.
        for provider, action in [
            ("diagnosticProvider", "diagnostic"),
            ("documentSymbolProvider", "documentSymbol"),
            ("hoverProvider", "hover"),
            ("completionProvider", "completion"),
        ]:
            if caps.get(provider) is None or caps[provider] is False:
                continue
            extra = {}
            if action in {"hover", "completion"}:
                extra["position"] = {"line": 0, "character": 0}
            answer = await self.request(
                "textDocument/" + action, textDocument=self.document, **extra
            )
            if action == "diagnostic":
                self.record(answer["items"])
            elif action == "documentSymbol" and answer is not None and not isinstance(answer, list):
                raise ValueError("invalid document symbols")
            elif action == "hover" and answer is not None and not isinstance(answer, dict):
                raise ValueError("invalid hover response")
            elif (
                action == "completion"
                and answer is not None
                and not isinstance(answer, (list, dict))
            ):
                raise ValueError("invalid completions")
            break
        else:
            raise ValueError("no supported document request")
        await self.send(method="textDocument/didClose", params={"textDocument": self.document})
        await self.request("shutdown")
        self.stage = "exit"
        await self.send(method="exit")
        self.process.stdin.close()
        if await self.process.wait() != 0:
            raise ValueError(f"server exited with {self.process.returncode}")
        return action


async def smoke(command, language, sample):
    with tempfile.TemporaryDirectory(prefix="sig-lsp-") as tmp:
        home = Path(tmp).resolve()
        workspace = home / "workspace"
        workspace.mkdir()
        document = workspace / sample
        document.parent.mkdir(parents=True, exist_ok=True)
        source = ROOT / sample
        if source.resolve() != source:
            raise RuntimeError(f"unexpected linked document {sample}")
        if language in CONFIG:
            config = ROOT / CONFIG[language]
            if config.resolve() != config:
                raise RuntimeError(f"unexpected linked configuration {config.name}")
            shutil.copyfile(config, workspace / config.name)
        text = source.read_text(encoding="utf-8")
        document.write_text(text, encoding="utf-8")
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(home),
            "TMPDIR": str(home),
            "XDG_CACHE_HOME": str(home / "cache"),
            "XDG_CONFIG_HOME": str(home / "config"),
            "XDG_DATA_HOME": str(home / "data"),
            "XDG_STATE_HOME": str(home / "state"),
            "DOTNET_CLI_TELEMETRY_OPTOUT": "1",
            "RAYON_NUM_THREADS": "2",
            "LANG": "en_US.UTF-8",
        }
        process = await asyncio.create_subprocess_exec(
            *command.split(),
            cwd=workspace,
            env=env,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            start_new_session=True,
        )
        client = Client(process, workspace, document)
        try:
            action = await asyncio.wait_for(client.probe(language, text), timeout=TIMEOUT)
        except TimeoutError:
            raise RuntimeError(f"{client.stage} timed out after {TIMEOUT}s") from None
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
            asyncio.IncompleteReadError,
            asyncio.LimitOverrunError,
        ) as exc:
            raise RuntimeError(f"{client.stage} failed ({exc})") from None
        finally:
            if process.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
                await process.communicate()
        print(
            f"{command} · {sample} · {action} · {client.diagnostics} diagnostics, {client.errors} errors",
            flush=True,
        )
        if client.first_error:
            print(f"  {client.first_error}", flush=True)
        return not client.errors


async def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("languages", nargs="*", choices=SERVERS)
    failed = []
    for name in parser.parse_args().languages or SERVERS:
        try:
            if await smoke(*SERVERS[name]):
                continue
        except (RuntimeError, OSError) as exc:
            print(f"{name} · {exc}", flush=True)
        failed.append(name)
    if failed:
        raise SystemExit("LSP checks failed for " + ", ".join(failed))


if __name__ == "__main__":
    asyncio.run(main())
