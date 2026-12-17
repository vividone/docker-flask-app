# Docker Containerization Complete: Packaging a Flask App with Docker

> This project packages a small Flask web app, its Python runtime and its dependencies into one portable Docker image. The image runs the same way on any machine with Docker, which solves the "it works on my machine" problem. The project then optimizes that image from **1.65GB to 187MB**, makes it shut down cleanly, runs it as a non-root user, and adds a health check.

![Flask app served from the optimized container at localhost:8080](screenshots/13-browser-optimized.png)

---

## Quick Start

```bash
# Build the image
docker build -t flask-app:1.0.0 .

# Run it, mapping host port 8080 -> container port 5000
docker run -d --name flask-app -p 8080:5000 flask-app:1.0.0

# Verify
docker ps --filter name=flask-app      # STATUS should show (healthy) after ~10s
curl http://localhost:8080/health      # {"status":"ok","version":"1.0.0"}
# then open http://localhost:8080 in a browser

# Stop and remove
docker stop flask-app && docker rm flask-app
```

## Results at a Glance

All values below come from real runs in this repo. The raw outputs are in [`docs/outputs/`](docs/outputs/).

| Metric | Naive image (`Dockerfile.naive`) | Optimized image (`Dockerfile`) | Evidence |
|---|---|---|---|
| Base image | `python:3.12` (full Debian) | `python:3.12-slim` | Dockerfiles |
| Image size (disk usage) | **1.65GB** | **187MB** (~89% smaller) | [09](screenshots/09-docker-images-compare.png) |
| Rebuild after a code-only change | Reinstalls all dependencies (`COPY . .` comes before `pip install`) | **1.98s**, every dependency layer `CACHED` | [10](screenshots/10-build-cache.png) |
| `docker stop` time | **10.206s**, `Exited (137)` (SIGKILL) | **0.248s**, `Exited (0)` (clean shutdown) | [11](screenshots/11-signals-and-user.png) |
| Process user | `uid=0(root)` | `uid=10001(appuser)` | [11](screenshots/11-signals-and-user.png) |
| Web server | Flask dev server (prints "Do not use it in a production deployment") | gunicorn, 2 workers | [05](screenshots/05-docker-logs.png), [12](screenshots/12-docker-ps-healthy.png) |
| Health check | None | `HEALTHCHECK` on `/health` → `(healthy)` / `(unhealthy)` | [12](screenshots/12-docker-ps-healthy.png), [14](screenshots/14-docker-ps-unhealthy.png) |

## Table of Contents
1. [Objectives & Rubric Mapping](#1-objectives--rubric-mapping)
2. [Repository Structure & Naming](#2-repository-structure--naming)
3. [Task 1 — Prepare the Flask Application](#3-task-1--prepare-the-flask-application)
4. [Task 2 — Author the Dockerfile](#4-task-2--author-the-dockerfile)
5. [Task 3 — Build the Docker Image](#5-task-3--build-the-docker-image)
6. [Task 4 — Run and Map Ports](#6-task-4--run-and-map-ports)
7. [Task 5 — Manage the Container Lifecycle](#7-task-5--manage-the-container-lifecycle)
8. [Task 6 — Optimize the Build](#8-task-6--optimize-the-build)
9. [Git Workflow Evidence](#9-git-workflow-evidence)
10. [Real-World DevOps Mapping](#10-real-world-devops-mapping)
11. [Lessons Learned](#11-lessons-learned)

---

## 1. Objectives & Rubric Mapping

| Project goal / submission item | Where it is proven |
|---|---|
| Images (static blueprints) vs containers (running instances) | [§2 Naming](#2-repository-structure--naming), [§5 Task 3](#5-task-3--build-the-docker-image), [§7 Task 5](#7-task-5--manage-the-container-lifecycle) |
| Declarative Dockerfile | [§4 Task 2](#4-task-2--author-the-dockerfile), [§8 Task 6](#8-task-6--optimize-the-build) |
| Dependencies isolated from the host | [§3 Task 1](#3-task-1--prepare-the-flask-application) (pinned `requirements.txt`, installed only inside the image) |
| Lifecycle: build, run, stop, troubleshoot | [§5](#5-task-3--build-the-docker-image), [§6](#6-task-4--run-and-map-ports), [§7](#7-task-5--manage-the-container-lifecycle) |
| Port mapping to the host | [§6 Task 4](#6-task-4--run-and-map-ports), including three failure probes |
| Efficient, secure, lightweight images | [§8 Task 6](#8-task-6--optimize-the-build) |
| Final **Dockerfile** | [`Dockerfile`](Dockerfile) (baseline kept as [`Dockerfile.naive`](Dockerfile.naive)) |
| **requirements.txt** | [`requirements.txt`](requirements.txt) |
| **README** with build and run commands | [Quick Start](#quick-start) and each task section |
| **Screenshot** of the app in a browser via the mapped port | [02](screenshots/02-browser-localhost-8080.png) (v1) and [13](screenshots/13-browser-optimized.png) (optimized) |

## 2. Repository Structure & Naming

```text
docker-flask-app/
├── app/
│   ├── __init__.py          # makes app/ a package so gunicorn can load app.app:app
│   ├── app.py               # Flask app: "/" page and "/health" endpoint
│   └── templates/
│       └── index.html       # renders hostname, Python version, app version, time
├── docs/outputs/            # raw terminal output captured during the lab
├── screenshots/             # numbered evidence screenshots 01–15
├── .dockerignore            # keeps .git, .venv, secrets and docs out of the build context
├── .gitignore
├── Dockerfile               # final optimized multi-stage Dockerfile
├── Dockerfile.naive         # unoptimized baseline, kept for comparison
├── requirements.txt         # pinned dependencies
└── README.md
```

**Naming convention used throughout:**

| Object | Name | How to tell |
|---|---|---|
| **Image** (read-only blueprint) | `flask-app:v1`, `flask-app:naive`, `flask-app:1.0.0` | Always has a `:tag`, listed by `docker images` |
| **Main container** (running instance) | `flask-app` | No tag, shown in the `NAMES` column of `docker ps` |
| **Probe containers** (throwaway tests) | `flask-app-dup`, `flask-app-noport`, `flask-app-wrongport`, `flask-app-frozen`, `flask-app-naive`, `flask-app-opt` | Removed right after each test |

Docker stores image names and container names in **separate namespaces**, so the image `flask-app:1.0.0` and the container `flask-app` can share a name. One image can start many containers. Each container gets its own writable layer on top of the image's read-only layers.

---

## 3. Task 1 — Prepare the Flask Application

### 3.1 Core Concept & Why It Matters
Before you can containerize an app, two things must be clear: what it runs, and what it depends on. Pinning exact versions in `requirements.txt` makes every build install the same dependencies. Installing them **inside the image**, not on the host, means they can never conflict with other projects or the host's system Python. That is the isolation goal of this project.

### 3.2 Mechanism

**`requirements.txt`**: exact pins (`==`), not ranges:
```text
Flask==3.1.2
gunicorn==23.0.0
```
- `Flask` is the web framework.
- `gunicorn` is a production WSGI server, used by the optimized image instead of Flask's built-in dev server.

**`app/app.py`**: the key design decisions:

| Code | Why |
|---|---|
| `@app.route("/health")` returns `{"status":"ok"}` with HTTP 200 | A cheap endpoint for Docker's `HEALTHCHECK` (and later Kubernetes probes) to ask whether the app is serving requests, not just whether the process exists |
| `socket.gethostname()` shown on the page | Inside a container, the hostname is the short container ID, so the browser screenshot proves which container served the page |
| `app.run(host="0.0.0.0", ...)` | Listens on **all** interfaces. With `127.0.0.1`, the app would only be reachable from inside the container, and port mapping would fail |
| `APP_VERSION` / `PORT` read from env vars | Configuration comes from the environment, not hard-coded values (a 12-factor app practice) |
| `app/__init__.py` | Makes `app/` a Python package, so gunicorn can import `app.app:app` |

### 3.3 Verification Outcome
The app answers on both routes when running in a container (see [Task 4](#6-task-4--run-and-map-ports)):
```text
$ curl -s localhost:8080/health
{"status":"ok","version":"1.0.0"}
```

---

## 4. Task 2 — Author the Dockerfile

### 4.1 Core Concept & Why It Matters
A Dockerfile is a **declarative recipe**: each instruction describes the state the image should be in, and Docker builds it the same way every time. That replaces manual setup steps ("install Python, then pip install...") with a version-controlled file that anyone can rebuild.

### 4.2 Mechanism: first version (kept as `Dockerfile.naive`)
The first working Dockerfile was deliberately simple. [Task 6](#8-task-6--optimize-the-build) measures and fixes its problems.

```dockerfile
FROM python:3.12
WORKDIR /app
COPY . .
RUN pip install -r requirements.txt
EXPOSE 5000
CMD python app/app.py
```

| Instruction | What it does | When it runs |
|---|---|---|
| `FROM python:3.12` | Sets the base image (Debian plus Python 3.12) that every later layer sits on | Build |
| `WORKDIR /app` | Creates `/app` and makes it the working directory for later instructions | Build |
| `COPY . .` | Copies the build context (the project folder) into the image | Build, new layer |
| `RUN pip install -r requirements.txt` | Runs pip at **build time** and saves the installed packages as a layer | Build, new layer |
| `EXPOSE 5000` | **Documentation only.** Records which port the app uses; it does **not** publish anything (see Probe 2 in Task 4) | Metadata |
| `CMD python app/app.py` | Default command when a **container starts** | Run |

**Build time vs run time:** `RUN` executes once, during `docker build`, and its result is frozen into the image. `CMD` executes every time a container starts.

### 4.3 Verification Outcome
The image built and served the app (Tasks 3 and 4), but measurements exposed four problems, all fixed in Task 6:
1. Image size: **1.65GB** (full Debian base, compilers, docs).
2. `COPY . .` comes before `pip install`, so **any** code change invalidates the dependency layer.
3. Shell-form `CMD` makes `/bin/sh` PID 1, so `docker stop` took **10.256s** and ended in `Exited (137)`.
4. It runs as **root** and uses Flask's **development server**.

---

## 5. Task 3 — Build the Docker Image

### 5.1 Core Concept & Why It Matters
`docker build` turns the Dockerfile into an **image**: an immutable, layered filesystem plus metadata (default command, exposed ports, user, health check). Each `RUN`, `COPY` and `ADD` creates a **layer**. Layers are content-addressed and cached, so unchanged steps are reused on later builds.

### 5.2 Mechanism

```bash
docker build -t flask-app:v1 .                      # first version
docker build -t flask-app:naive -f Dockerfile.naive .
docker build -t flask-app:1.0.0 .                   # optimized
docker images flask-app                             # list and verify
```

| Part | Meaning |
|---|---|
| `docker build` | Sends the **build context** to the Docker daemon and runs the Dockerfile instructions |
| `-t flask-app:1.0.0` | Tags the image as `name:tag`. Without a tag, the image is only addressable by its ID |
| `-f Dockerfile.naive` | Uses a Dockerfile other than the default `./Dockerfile` |
| `.` | The build context: the only files `COPY` can see (filtered by `.dockerignore`) |

### 5.3 Verification Outcome
```text
$ time docker build -t flask-app:1.0.0 . && docker images flask-app
[+] Building 10.1s (14/14) FINISHED                                    docker:default
 ...
 => [builder 4/4] RUN pip wheel --no-cache-dir --wheel-dir /wheels -r requirements.txt   6.5s
 => [runtime 4/4] COPY --chown=appuser:appuser app/ ./app/                               0.0s
 => => naming to docker.io/library/flask-app:1.0.0                                       0.0s

real    0m10.257s
IMAGE             ID             DISK USAGE   CONTENT SIZE   EXTRA
flask-app:1.0.0   6b72fd958147        187MB         45.5MB
flask-app:naive   4b740d3b3b3f       1.65GB          424MB
flask-app:v1      b4d2dd12b43b       1.67GB          430MB    U
```
- `naive` and `v1` come from the **same** Dockerfile. `v1` is 20MB larger, most likely because it was built before `.dockerignore` existed, so `COPY . .` also copied `.git` and `.venv` into the image. That is a concrete reason `.dockerignore` matters.
- `U` = image currently in use by a container.
- Full log: [`docs/outputs/image-compare.txt`](docs/outputs/image-compare.txt)

![docker images comparing naive and optimized sizes](screenshots/09-docker-images-compare.png)

---

## 6. Task 4 — Run and Map Ports

### 6.1 Core Concept & Why It Matters
Each container has its **own network namespace**: its own interfaces and its own `localhost`. A service listening on port 5000 inside the container is unreachable from the host until the port is **published**. `-p HOST:CONTAINER` makes Docker add a NAT rule that forwards traffic from the host port to the container port.

### 6.2 Mechanism

```bash
docker run -d --name flask-app -p 8080:5000 flask-app:v1
```

| Flag | Meaning |
|---|---|
| `-d` | Detached: runs in the background and prints the container ID |
| `--name flask-app` | A stable name for later commands (Docker 29 requires at least 2 characters) |
| `-p 8080:5000` | **Host** port 8080 → **container** port 5000. Left side = where you connect, right side = where the app listens |
| `flask-app:v1` | The **image** to create the container from |

### 6.3 Verification Outcome: valid run (Exit 0)
```text
$ docker run -d --name flask-app -p 8080:5000 flask-app:v1
9bbaf6a47c977e2a64740d46f38ec803e9320fce11ad6a85aee238cf97638b08
$ docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
NAMES       IMAGE          STATUS          PORTS
flask-app   flask-app:v1   Up 11 seconds   0.0.0.0:8080->5000/tcp, [::]:8080->5000/tcp
```
![docker run and docker ps showing the port mapping](screenshots/01-docker-ps-running.png)

**In the browser, via the mapped host port:** the page shows hostname **`9bbaf6a47c97`**, the first 12 characters of the container ID above. That proves the page was served by that container through `localhost:8080`. (This is the v1 image with the original plain-text template; the styled page from the final image is in [Task 6](#83-verification-outcome).)

![Flask app in the browser at localhost:8080](screenshots/02-browser-localhost-8080.png)

### 6.4 Failure probes (edge cases)

**Probe 1: host port already allocated** (while `flask-app` holds 8080)
```text
$ docker run -d --name flask-app-dup -p 8080:5000 flask-app:v1; echo "Exit $?"
2c1f2bbc283472116c31188915d5ffab470cf29c04bc427e8f322f3023b6bdc8
docker: Error response from daemon: failed to set up container networking: driver failed programming
external connectivity on endpoint flask-app-dup (...): Bind for 0.0.0.0:8080 failed: port is already allocated
Exit 125
```
**Why:** only one process can bind a host port. Exit **125** means the Docker daemon failed, not the app. Docker had already created the container, so it was removed with `docker rm flask-app-dup`.

![port conflict probe](screenshots/03-probe-port-conflict.png)

**Probe 2: no `-p`** (port not published) and **Probe 3: wrong container port**
```text
$ docker run -d --name flask-app-noport flask-app:v1
c137d691648ca9aef3960136c2ff65d6a96ef3746b4b79805dcf7882c32ba597
$ docker port flask-app-noport | wc -l
0
$ curl -s --max-time 2 http://localhost:5000/health; echo "Exit $?"
Exit 7

$ docker run -d --name flask-app-wrongport -p 8081:8000 flask-app:v1
d924703a52e865277471b8163111b61adbda213b4c5d87f89a6907a1289b9e2b
$ sleep 2; curl -s --max-time 2 http://localhost:8081/health; echo "Exit $?"
Exit 56
```
| Probe | Result | Explanation |
|---|---|---|
| No `-p` | 0 mappings, curl **Exit 7** (couldn't connect) | `EXPOSE 5000` alone publishes nothing, so nothing on the host listens |
| `-p 8081:8000` | curl **Exit 56** (connection reset) | Docker accepts on 8081 and forwards to port 8000, but Flask listens on 5000, so the connection is reset |

![no-port and wrong-port probes](screenshots/04-probe-noport-wrongport.png)

Full log of all three probes, including cleanup: [`docs/outputs/port-probes.txt`](docs/outputs/port-probes.txt)

---

## 7. Task 5 — Manage the Container Lifecycle

### 7.1 Core Concept & Why It Matters
A container moves through states: `created → running → (paused) → exited → removed`. Knowing what each command does to that state, and what the exit codes mean, is the basis of troubleshooting in any container platform.

### 7.2 Mechanism

| Command | Effect |
|---|---|
| `docker logs [-f] <name>` | Shows the container's stdout/stderr (`-f` follows live) |
| `docker stop <name>` | Sends **SIGTERM**, waits **10s**, then sends **SIGKILL** |
| `docker start <name>` | Starts an exited container again (same writable layer, same ID) |
| `docker restart <name>` | `stop` followed by `start` |
| `docker rm <name>` | Deletes the container and its writable layer. **The image is untouched** |
| `docker rm -f <name>` | Force-removes a running container (SIGKILL, then delete) |

### 7.3 Verification Outcome

**Logs:** the v1 image runs Flask's dev server, which warns against production use:
```text
$ docker logs --tail 10 flask-app
 * Serving Flask app 'app'
 * Debug mode: off
WARNING: This is a development server. Do not use it in a production deployment. Use a production WSGI server instead.
 * Running on all addresses (0.0.0.0)
 * Running on http://127.0.0.1:5000
 * Running on http://172.17.0.2:5000
Press CTRL+C to quit
172.17.0.1 - - [17/Dec/2026 14:24:54] "GET /health HTTP/1.1" 200 -
172.17.0.1 - - [17/Dec/2026 14:25:04] "GET / HTTP/1.1" 200 -
```
![docker logs](screenshots/05-docker-logs.png)

**Stop:** this took 10 seconds and ended in exit code 137:
```text
$ time docker stop flask-app
flask-app
real    0m10.256s
$ docker ps -a --filter name=^flask-app$ --format 'table {{.Names}}\t{{.Status}}'
NAMES       STATUS
flask-app   Exited (137) 11 seconds ago
$ curl -s --max-time 2 http://localhost:8080/health; echo "Exit $?"
Exit 7
```
**Why 10s and 137?** `CMD python app/app.py` is **shell form**, so Docker runs `/bin/sh -c "python app/app.py"` and **`sh` becomes PID 1**. `sh` does not forward SIGTERM to Python. Docker waits out the 10-second grace period and sends SIGKILL, and 128 + 9 = **137**. In production, that means dropped requests on every deploy. Task 6 fixes it.

![docker stop showing Exited (137)](screenshots/06-docker-stop-exited.png)

**Start / restart:** `docker start flask-app` and `docker restart flask-app` bring the same container back (`Up X seconds`).

**Remove:** Docker refuses to delete a running container:
```text
$ docker rm flask-app; echo "Exit $?"
Error response from daemon: cannot remove container "flask-app": container is running: stop the container before removing or force remove
Exit 1
$ docker stop flask-app && docker rm flask-app
flask-app
flask-app
$ docker ps -a --filter name=^flask-app$ --format '{{.Names}}' | wc -l
0
```
The container is gone, but the image `flask-app:v1` still exists, so new containers can be started from it any time.

![docker rm on a running container, then stop and rm](screenshots/07-docker-rm.png)

### 7.4 Exit code reference

| Code | Meaning | Seen in this lab |
|---|---|---|
| 0 | Clean exit | optimized `docker stop` |
| 1 | Command error | `docker rm` on a running container |
| 7 | curl: couldn't connect | stopped container, no `-p` |
| 56 | curl: connection reset | wrong container port |
| 125 | Docker daemon error | port already allocated |
| 137 | Killed by SIGKILL (128 + 9) | v1 / naive `docker stop` |
| 143 | Terminated by SIGTERM (128 + 15) | (an app that exits on SIGTERM without handling it) |

---

## 8. Task 6 — Optimize the Build

### 8.1 Core Concept & Why It Matters
Image size and build speed directly affect CI/CD time, registry storage, how fast Kubernetes nodes can pull images, and attack surface: every extra package is a potential CVE. Three techniques do most of the work:
- **Lightweight base images**
- **Layer ordering** for cache reuse
- **Multi-stage builds**, so build-time tools never reach the final image

### 8.2 Mechanism: the final `Dockerfile`

```dockerfile
# syntax=docker/dockerfile:1
# ---------- Stage 1: builder ----------
FROM python:3.12-slim AS builder
WORKDIR /build
COPY requirements.txt .
RUN pip wheel --no-cache-dir --wheel-dir /wheels -r requirements.txt

# ---------- Stage 2: runtime ----------
FROM python:3.12-slim AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=5000

WORKDIR /app

RUN --mount=type=bind,from=builder,source=/wheels,target=/wheels \
    pip install --no-cache-dir --no-index --find-links=/wheels /wheels/* \
    && useradd --create-home --uid 10001 appuser

COPY --chown=appuser:appuser app/ ./app/

USER appuser
EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://localhost:5000/health', timeout=2).status == 200 else 1)"

CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "2", "--access-logfile", "-", "app.app:app"]
```

**Each optimization explained on its own:**

| # | Change | What it does under the hood | Benefit |
|---|---|---|---|
| 1 | `python:3.12` → **`python:3.12-slim`** | Slim drops compilers, headers and docs from the Debian base | Most of the 1.65GB → 187MB drop |
| 2 | **`.dockerignore`** | Filters the build context before it is sent to the daemon | Context is 276B instead of the whole folder; `.git`, `.venv` and `.env` can never reach a layer |
| 3 | **`COPY requirements.txt` before `COPY app/`** | A layer's cache key depends on its instruction and input files. Dependencies now come before code, so code edits don't invalidate them | Rebuild after a code change: **1.98s** |
| 4 | **Multi-stage (`AS builder`)** | Wheels are built in a throwaway stage; only the final stage becomes the image | Build tooling and pip caches never ship |
| 5 | **`RUN --mount=type=bind,from=builder`** | The wheel files are visible only while this `RUN` executes. They are never a layer | A `COPY` followed by `rm` would still ship the wheels in the `COPY` layer, because deleting in a later layer never shrinks an earlier one |
| 6 | `--no-cache-dir` | pip doesn't keep downloaded archives | Smaller layer |
| 7 | `PYTHONUNBUFFERED=1` | stdout/stderr are not buffered | Logs appear in `docker logs` immediately |
| 8 | `PYTHONDONTWRITEBYTECODE=1` | No `.pyc` files written at run time | Container filesystem stays clean |
| 9 | **`useradd` + `USER appuser` (uid 10001)** | The process runs without root privileges | A compromised app can't modify system files |
| 10 | `COPY --chown=appuser:appuser` | Sets file ownership during the copy | No extra `chown` layer that would duplicate the files |
| 11 | **gunicorn** instead of `app.run()` | Production WSGI server with a master process and 2 worker processes | No dev-server warning; handles concurrent requests |
| 12 | **Exec-form `CMD ["gunicorn", ...]`** | No `/bin/sh -c` wrapper, so gunicorn **is PID 1** and receives SIGTERM directly | `docker stop` in **0.248s** with `Exited (0)` |
| 13 | **`HEALTHCHECK`** | Docker runs the probe inside the container and records `starting` / `healthy` / `unhealthy` | Detects a process that is "Up" but not serving |

**HEALTHCHECK flags, one by one:**

| Flag | Value | Meaning |
|---|---|---|
| `--interval` | 30s | Time between probes |
| `--timeout` | 3s | A probe slower than this counts as a failure |
| `--start-period` | 10s | Boot grace period; failures here don't count toward `retries` |
| `--retries` | 3 | Consecutive failures before the status becomes `unhealthy` |
| `CMD python -c ...` | exit 0 / 1 | Exit 0 = healthy, 1 = unhealthy. Uses Python's `urllib` because the slim image has no `curl` |

### 8.3 Verification Outcome

**a) Size:** 1.65GB → 187MB (see [Task 3](#53-verification-outcome) and screenshot 09).

**b) Layer caching:** after changing one word in `app/templates/index.html`:
```text
$ time docker build --progress=plain -t flask-app:1.0.0 . > docs/outputs/build-cache.txt 2>&1; echo "Exit $?"
real    0m1.984s
Exit 0
$ grep -E "^#[0-9]+ (\[(builder|runtime)|CACHED)|ERROR" docs/outputs/build-cache.txt
#8 [builder 3/4] COPY requirements.txt .
#8 CACHED
#9 [builder 4/4] RUN pip wheel --no-cache-dir --wheel-dir /wheels -r requirements.txt
#9 CACHED
#10 [runtime 2/4] WORKDIR /app
#10 CACHED
#12 [runtime 3/4] RUN --mount=type=bind,from=builder,source=/wheels,target=/wheels  pip install ...
#12 CACHED
#13 [runtime 4/4] COPY --chown=appuser:appuser app/ ./app/
```
Only the code layer (`#13`) was rebuilt. Full log: [`docs/outputs/build-cache.txt`](docs/outputs/build-cache.txt)

![build cache proof](screenshots/10-build-cache.png)

**c) Signal handling and non-root user:** naive vs optimized, side by side:
```text
$ time docker stop flask-app-naive
real    0m10.206s
$ time docker stop flask-app-opt
real    0m0.248s
$ docker ps -a --filter name=flask-app- --format 'table {{.Names}}\t{{.Status}}'
NAMES             STATUS
flask-app-opt     Exited (0) Less than a second ago
flask-app-naive   Exited (137) Less than a second ago
$ docker run --rm --entrypoint id flask-app:naive
uid=0(root) gid=0(root) groups=0(root)
$ docker run --rm --entrypoint id flask-app:1.0.0
uid=10001(appuser) gid=10001(appuser) groups=10001(appuser)
```
![stop timing and user comparison](screenshots/11-signals-and-user.png)

**d) Healthy container on the optimized image (final version, with the styled page):**
```text
$ docker build -q -t flask-app:1.0.0 .
sha256:d7e8d8bfa979fccb7aa96f1429724d57dc5d5adc4b285ed91c02be4cede5af03
$ docker run -d --name flask-app -p 8080:5000 flask-app:1.0.0
16be927d23368324cc64125a0046f48ce1c7c870f38d3cea16047e0d079212e8
$ sleep 15 && docker ps --filter name=^flask-app$ --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
NAMES       IMAGE             STATUS                    PORTS
flask-app   flask-app:1.0.0   Up 15 seconds (healthy)   0.0.0.0:8080->5000/tcp, [::]:8080->5000/tcp
$ curl -s localhost:8080/health
{"status":"ok","version":"1.0.0"}
$ docker logs --tail 5 flask-app
[2026-12-17 19:30:52 +0000] [1] [INFO] Using worker: sync
[2026-12-17 19:30:52 +0000] [7] [INFO] Booting worker with pid: 7
[2026-12-17 19:30:52 +0000] [8] [INFO] Booting worker with pid: 8
127.0.0.1 - - [17/Dec/2026:19:30:57 +0000] "GET /health HTTP/1.1" 200 34 "-" "Python-urllib/3.12"
172.17.0.1 - - [17/Dec/2026:19:31:06 +0000] "GET /health HTTP/1.1" 200 34 "-" "curl/8.18.0"
```
- The `127.0.0.1 ... Python-urllib/3.12` line is Docker's `HEALTHCHECK` probing from **inside** the container. The `172.17.0.1 ... curl` line is a request from the host, arriving through the Docker bridge gateway via the mapped port.
- The logs show a gunicorn master (pid 1, so it receives SIGTERM) and two workers, with no dev-server warning.
- The browser shows hostname **`16be927d2336`**, which matches this container's ID.

![healthy container](screenshots/12-docker-ps-healthy.png)
![optimized app in the browser](screenshots/13-browser-optimized.png)

**e) Unhealthy probe:** the app is frozen with SIGSTOP. Intervals are shortened at run time for the demo:
```text
$ docker run -d --name flask-app-frozen -p 8082:5000 --health-interval=3s --health-timeout=2s --health-retries=2 flask-app:1.0.0
$ sleep 8 && docker ps --filter name=flask-app-frozen --format 'table {{.Names}}\t{{.Status}}'
flask-app-frozen   Up 8 seconds (healthy)
$ docker exec flask-app-frozen python -c "...send SIGSTOP to every gunicorn process..."
$ sleep 12 && docker ps --filter name=flask-app-frozen --format 'table {{.Names}}\t{{.Status}}'
flask-app-frozen   Up 20 seconds (unhealthy)
$ docker inspect --format '{{range .State.Health.Log}}{{.ExitCode}} {{end}}' flask-app-frozen
0 -1 -1
```
**Why this matters:** the process still exists, so `docker ps` says **"Up"**, but it can no longer answer requests. The health log shows one pass (`0`) followed by two timeouts (`-1`). After `--health-retries=2` failures, Docker marks it `unhealthy`. Without a health check, this outage would be invisible. Full command: [`docs/outputs/unhealthy.txt`](docs/outputs/unhealthy.txt)

![unhealthy probe](screenshots/14-docker-ps-unhealthy.png)

---

## 9. Git Workflow Evidence

Each task was developed on its own feature branch and merged into `main` with `--no-ff`, which keeps a merge commit per feature so the history shows where each feature came from. Commits use conventional prefixes (`feat:`, `chore:`, `test:`, `docs:`, `merge:`).

| Branch | Scope |
|---|---|
| `feat/flask-app` | Task 1: Flask app and pinned requirements |
| `feat/dockerfile` | Tasks 2–5: first Dockerfile, run, port probes, lifecycle |
| `feat/optimize-image` | Task 6: slim multi-stage Dockerfile, `.dockerignore`, health check, evidence |
| `docs/readme` | This README |

**Captured while `feat/dockerfile` was still active (before merging):**
```text
$ git branch -a && git log --oneline --graph --all | head -15
* feat/dockerfile
  feat/flask-app
  main
* 275e3c7 test: record port-mapping and failure-probe outputs
* 2d582ea test: record port-mapping and failure-probe outputs
* 217974a feat: add initial Dockerfile
*   9bacf3b merge: feat/flask-app into main
|\
| * 18c3981 chore: pin Flask and gunicorn versions
| * d360ae8 feat: add Flask app with index page and /health endpoint
|/
* a730591 chore: initialize repository structure
```
![feature branch active](screenshots/08-git-branch-active.png)

**Captured while `feat/optimize-image` was still active:**
```text
$ git branch -a
  feat/dockerfile
  feat/flask-app
* feat/optimize-image
  main
$ git log --oneline --graph --all | head -15
* a1600f8 test: record optimization evidence (image size, cache, signals, health)
* 5a8703b test: change template text to demonstrate layer caching
* d10ba87 chore: add .dockerignore to shrink build context and keep secrets out
* 63c56ee feat: multi-stage slim Dockerfile with healthcheck and non-root user
* d738e10 chore: keep unoptimized Dockerfile as baseline
*   3498462 merge: feat/dockerfile into main
|\
| * cc61c11 chore: updated Dockerfile
| * 275e3c7 test: record port-mapping and failure-probe outputs
| * 2d582ea test: record port-mapping and failure-probe outputs
| * 217974a feat: add initial Dockerfile
|/
*   9bacf3b merge: feat/flask-app into main
```
![optimize branch active](screenshots/15-git-branch-optimize.png)

---

## 10. Real-World DevOps Mapping

| Concept in this lab | Production equivalent |
|---|---|
| Image vs container | One image in a registry → many replicas (Kubernetes Pods, ECS tasks) |
| Pinned `requirements.txt` + Dockerfile | Reproducible CI builds: the same commit always produces the same image |
| `-p 8080:5000` | Kubernetes `Service` / `Ingress`, cloud load balancer target port |
| Layer caching | CI pipelines cache layers (`--cache-from`, BuildKit cache) so builds take seconds, not minutes |
| Small slim image | Faster pulls during autoscaling and rollouts, less registry storage, fewer CVEs in scans |
| `.dockerignore` | Prevents leaking `.env` secrets or `.git` history into images pushed to a registry |
| Exec-form `CMD` / SIGTERM handling | Graceful shutdown during rolling deploys; Kubernetes sends SIGTERM, waits `terminationGracePeriodSeconds`, then SIGKILL, just like `docker stop` |
| `USER appuser` | Kubernetes `securityContext.runAsNonRoot: true`, enforced by Pod Security Standards |
| `HEALTHCHECK` + `/health` | Kubernetes `livenessProbe` / `readinessProbe`, load balancer health checks |
| Exit codes 137 / 143 | `OOMKilled` and termination reasons in `kubectl describe pod` |

## 11. Lessons Learned

- **`EXPOSE` is not `-p`.** Probe 2 proved that an exposed but unpublished port is unreachable (curl Exit 7).
- **Instruction order is a performance feature.** Moving `COPY requirements.txt` above the code cut rebuilds to under 2 seconds.
- **Deleting files in a later layer doesn't shrink an image.** That is why the wheels are bind-mounted instead of copied and then removed.
- **Shell-form `CMD` silently breaks graceful shutdown.** The 10-second `Exited (137)` is easy to miss unless you time `docker stop`.
- **"Up" is not "healthy".** The frozen-process probe showed a running container that served nothing, and only the `HEALTHCHECK` caught it.
- **Verify which image you are looking at.** An old image with the same tag can make a failed build look successful. Checking the image ID (`6b72fd958147`) and running `wc -c Dockerfile` caught an empty Dockerfile during this lab.
