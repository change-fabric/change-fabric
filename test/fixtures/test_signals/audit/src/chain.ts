export function link1() {
  link2();
}

export function link2() {
  link3();
}

export function link3() {
  link4();
}

export function link4() {
  expect(1 + 1).toBe(2);
}

export function short1() {
  short2();
}

export function short2() {
  short3();
}

export function short3() {
  expect(2 + 2).toBe(4);
}
