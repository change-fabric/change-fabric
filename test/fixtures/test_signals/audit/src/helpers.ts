export function check(actual: number, expected: number) {
  expect(actual).toBe(expected);
}

export function verifySomething(x: number) {
  return x + 1;
}

export function assertReady(x: number) {
  return Math.max(x, 0);
}

export function shouldWork() {
  return 1;
}
