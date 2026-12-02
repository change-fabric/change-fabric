import { check, verifySomething, assertReady, shouldWork } from './helpers';
import { link1, short1 } from './chain';
import { magic } from 'some-outside-lib';

it('imported helper that asserts is an assertion', () => {
  check(1, 1);
});

it('misleadingly named helpers assert nothing', () => {
  verifySomething(1);
  assertReady(2);
  shouldWork();
});

it('helper from an outside package is unknown', () => {
  magic();
});

it('chain deeper than three is unknown', () => {
  link1();
});

it('chain of exactly three still counts', () => {
  short1();
});

it('bare expect without a matcher is not an assertion', () => {
  const total = 3;
  expect(total);
});

it('empty body has no assertion', () => {});
