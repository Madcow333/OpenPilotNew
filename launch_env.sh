#!/usr/bin/env bash

export OMP_NUM_THREADS=1
export MKL_NUM_THREADS=1
export NUMEXPR_NUM_THREADS=1
export OPENBLAS_NUM_THREADS=1
export VECLIB_MAXIMUM_THREADS=1

# On AGNOS, prefer the managed venv runtime (has required Python deps like pycapnp).
if [ -x /usr/local/venv/bin/python3 ]; then
  export PATH="/usr/local/venv/bin:${PATH}"
fi

# Prefer the OS already on this comma so fork installs do not force the AGNOS updater on boot.
if [ -z "$AGNOS_VERSION" ]; then
  if [ -r /VERSION ]; then
    export AGNOS_VERSION="$(tr -d '\n\r' < /VERSION)"
  else
    export AGNOS_VERSION="20.8"
  fi
fi

export STAGING_ROOT="/data/safe_staging"
