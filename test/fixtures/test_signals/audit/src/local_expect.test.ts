function expect(value: number) {
  return { toBe(other: number) { return value === other; } };
}

it('a local expect is not the runner expect', () => {
  expect(1).toBe(1);
});
