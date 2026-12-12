import os
import time

import redis
from flask import Flask

app = Flask(__name__)
r = redis.Redis(
    host=os.getenv("REDIS_HOST", "redis"),
    port=6379,
    socket_connect_timeout=1,  # fail fast when Redis is gone...
    socket_timeout=1,          # ...and when it hangs mid-request
)
VERSION = os.getenv("APP_VERSION", "1.0")
POD = os.getenv("HOSTNAME", "unknown")


@app.route("/")
def hit():
    n = r.incr("hits")
    return f"hits={n} pod={POD} version={VERSION}\n"


@app.route("/healthz")  # liveness: is the process alive? Never touches Redis.
def healthz():
    return "ok\n"


@app.route("/ready")  # readiness: can this pod serve traffic? Needs Redis.
def ready():
    r.ping()
    return "ready\n"


@app.route("/burn")  # burns CPU for 0.5 s, used to trigger the autoscaler
def burn():
    end = time.time() + 0.5
    while time.time() < end:
        pass
    return "burned\n"


@app.errorhandler(redis.exceptions.RedisError)
def redis_down(err):
    # 503 instead of a generic 500 makes the failure obvious in curl output.
    return f"redis unavailable: {type(err).__name__} pod={POD}\n", 503
