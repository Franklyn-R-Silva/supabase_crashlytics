volatile int *target;

static inline __attribute__((always_inline)) void store(int value) {
  *target = value;
}

__attribute__((noinline)) int write_target(int value) {
  store(value);
  return value;
}

int crash_now(int value) {
  return write_target(value) + 1;
}
