"""Minimal Flask app used to demonstrate Docker containerization."""
import os
import platform
import socket
from datetime import datetime, timezone

from flask import Flask, jsonify, render_template

app = Flask(__name__)
APP_VERSION = os.environ.get("APP_VERSION", "1.0.0")


@app.route("/")
def index():
    return render_template(
        "index.html",
        hostname=socket.gethostname(),       # container ID when running in Docker
        python_version=platform.python_version(),
        version=APP_VERSION,
        now=datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC"),
    )


@app.route("/health")
def health():
    """Liveness endpoint used by the Docker HEALTHCHECK."""
    return jsonify(status="ok", version=APP_VERSION), 200


if __name__ == "__main__":
    # 0.0.0.0 = listen on all interfaces. 127.0.0.1 would be unreachable from outside the container.
    app.run(host="0.0.0.0", port=int(os.environ.get("PORT", 5000)))
