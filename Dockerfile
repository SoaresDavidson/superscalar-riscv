# Simulation environment: Verilator for `make test` and `make lint`, the same
# image and version as CI (.github/workflows/ci.yml); it already has make and g++.
# Usage:
#   docker build -t superscalar-riscv .
#   docker run --rm -v "$PWD":/work superscalar-riscv            # make test
#   docker run --rm -v "$PWD":/work superscalar-riscv make lint
FROM verilator/verilator:v5.054

WORKDIR /work
COPY . .

# The image's entrypoint is verilator itself; run make instead.
ENTRYPOINT []
CMD ["make", "test"]
