async ({glide}) => {
  const shell = globalThis.__xenonShell, room = shell?.room, node = room?.parentNode;
  if (!node) return;
  shell.rising = null;
  if (await glide(room, () => room.parentNode === node, move => {
    const end = Math.max(0, node.scrollHeight - node.clientHeight - room.offsetHeight);
    move(node, Math.min(0, end - node.scrollTop));
  }) === 'replaced') return;
  room.remove();
  shell.room = null;
}
