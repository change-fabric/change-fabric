function double(n: number) {
  return n * 2;
}

describe('math', () => {
  test('jest global expect matcher', () => {
    expect(double(2)).toBe(4);
  });

  test('jest each rows', () => {
    expect(double(3)).toEqual(6);
  });
});
