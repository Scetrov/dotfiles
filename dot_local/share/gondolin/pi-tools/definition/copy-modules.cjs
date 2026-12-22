// Node's native recursive cp probes the guest's absolute vmlinuz symlink
// against the host /boot (often root-only). A filter selects the JS traversal,
// which copies the symlink itself. Scope this to Gondolin's module copy only.
const fs = require('node:fs');
const copy = fs.cpSync;
fs.cpSync = (src, dest, options) => {
  if (typeof src === 'string' && src.includes('/initramfs-root/lib/modules/') &&
      options?.dereference === false && !options.filter) {
    options = { ...options, verbatimSymlinks: true, filter: () => true };
  }
  return copy(src, dest, options);
};
