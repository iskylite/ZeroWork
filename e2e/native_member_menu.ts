import assert from 'node:assert/strict';

// Accept the caller's Harness: managed-file tests can load it from a custom prefix.
export async function openMemberMenu(
  request: (method: string, path: string, body?: object) => Promise<{ok: boolean}>,
  visible: (id: string) => Promise<any>,
  id: string,
) {
  const {rect} = await visible(`groups.drag.${id}`);
  const point = {x: rect.x + rect.w / 2, y: rect.y + rect.h / 2, button: 'right'};
  assert((await request('POST', '/mouse_down', point)).ok);
  assert((await request('POST', '/mouse_up', point)).ok);
  return visible('groups.member_menu');
}
