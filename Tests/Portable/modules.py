"""Exercise module selection before and after configuring a generated app."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

cli = sys.argv[1]


def run(*args, status=0):
    process = subprocess.run([cli, *args], capture_output=True, text=True, timeout=120)
    assert process.returncode == status, (args, process.returncode, process.stdout, process.stderr)
    return process.stdout


def check(*expected):
    assert json.loads(run("modules", "--json")) == {"modules": list(expected)}
    assert f'set(SERVERKIT_MODULES "{";".join(expected)}" CACHE STRING' in config.read_text()


run("new", "Modules")
os.chdir("Modules")
config = Path("modules.cmake")
guide = Path("AGENTS.md").read_bytes()
assert b"serverkit add postgres viewkit" in guide
assert "Enabled modules: none" in run("modules")
check()
run("add", "postgres", "viewkit", "postgres")
check("postgres", "viewkit")
run("add", "viewkit")
run("remove", "mcp")
check("postgres", "viewkit")
run("remove", "postgres,viewkit")
check()
assert not Path("build").exists()

for args in [("add",), ("remove",), ("modules", "extra"), ("add", "mcp", "unknown"),
             ("remove", "postgres", "bad"), ("add", "mcp,"), ("add", "mcp;postgres")]:
    run(*args, status=64)
    check()

# Keep comments, other CMake settings and the developer's AGENTS.md intact.
config.write_text("# project settings\n" + config.read_text() + 'set(OTHER "preserved")\n')
run("build")
subprocess.run(["cmake", "-S", ".", "-B", "build", "-DLOCAL_OPTION:STRING=keep"],
               check=True, capture_output=True)
run("add", "viewkit", "postgres")
check("viewkit", "postgres")
assert Path("build/serverkit-modules.txt").read_text() == "viewkit;postgres"
assert "LOCAL_OPTION:STRING=keep" in Path("build/CMakeCache.txt").read_text()
assert json.loads(run("context", "--json"))["modules"] == ["viewkit", "postgres"]
run("remove", "viewkit", "postgres")
check()
assert Path("build/serverkit-modules.txt").read_text() == ""
assert json.loads(run("context", "--json"))["modules"] == []
assert config.read_text().startswith("# project settings\n")
assert config.read_text().endswith('set(OTHER "preserved")\n')
assert Path("AGENTS.md").read_bytes() == guide
run("test")

# A teammate's change should apply on the next build, while a different
# explicit local override survives until a module command clears it.
# MCPKit arrives as committed objcpm files, without the installed package.
for command in [("init", "--app", "Modules", "--existing"),
                ("add", "github.com/baanmagnificatapps/mcpkit", "--tag", "v0.5.1")]:
    subprocess.run(["objcpm", *command], check=True, capture_output=True)
shutil.rmtree(".objcpm")
original = config.read_text()
config.write_text(original.replace('SERVERKIT_MODULES ""', 'SERVERKIT_MODULES "mcp"'))
assert json.loads(run("context", "--json"))["modules"] == ["mcp"]
subprocess.run(["cmake", "-S", ".", "-B", "build", "-DSERVERKIT_MODULES=viewkit"],
               check=True, capture_output=True)
config.write_text(original)
assert json.loads(run("context", "--json"))["modules"] == ["viewkit"]
run("add", "postgres")
assert json.loads(run("context", "--json"))["modules"] == ["postgres"]

# Never interpret or replace a dynamic project declaration.
config.write_text('set(SERVERKIT_MODULES "${CUSTOM_MODULES}")\n')
before = config.read_bytes()
run("add", "mcp", status=64)
assert config.read_bytes() == before
print("Module management checks passed")
