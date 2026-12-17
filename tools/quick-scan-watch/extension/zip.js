(function () {
  "use strict";

  const maximumBytes = 30 * 1024 * 1024;
  const maximumEntries = 0xfffe;
  const localHeaderBytes = 30;
  const directoryHeaderBytes = 46;
  const endRecordBytes = 22;
  const nameIsUTF8 = 0x0800;
  const dosDate = 0x0021; // 1980-01-01, with the time left at midnight.
  const encoder = new TextEncoder();
  const crcTable = new Uint32Array(256);

  for (let byte = 0; byte < crcTable.length; byte++) {
    let crc = byte;
    for (let bit = 0; bit < 8; bit++) {
      crc = (crc >>> 1) ^ ((crc & 1) ? 0xedb88320 : 0);
    }
    crcTable[byte] = crc;
  }

  function crc32(bytes) {
    let crc = 0xffffffff;
    for (const byte of bytes) {
      crc = (crc >>> 8) ^ crcTable[(crc ^ byte) & 0xff];
    }
    return (crc ^ 0xffffffff) >>> 0;
  }

  function pathKey(path) {
    if (typeof path !== "string" || !path.length || path.length > 0xffff || /[\uD800-\uDFFF]/u.test(path)) {
      throw new TypeError("ZIP entries require a valid UTF-8 file path.");
    }
    return path.split("/").map((part) => {
      const component = part.normalize("NFKC");
      // Prevent traversal and names that extractors may reinterpret on Windows.
      const invalidCharacters = /[\\/<>:"|?*\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]/u;
      const deviceName = /^(?:CON(?:IN\$|OUT\$)?|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:[ .]*\.|$)/i;
      if (!component || invalidCharacters.test(component) || /[ .]$/.test(component) || deviceName.test(component)) {
        throw new TypeError("Unsafe ZIP entry path.");
      }
      return component.toUpperCase();
    }).join("\0");
  }

  function build(entries) {
    if (!Array.isArray(entries)) throw new TypeError("ZIP entries must be an array.");
    if (entries.length > maximumEntries) throw new RangeError("Too many ZIP entries.");

    let localBytes = 0;
    let directoryBytes = 0;
    const records = [];
    for (const entry of entries) {
      if (!entry || typeof entry !== "object") throw new TypeError("Invalid ZIP entry.");
      const { path, bytes } = entry;
      if (!ArrayBuffer.isView(bytes) || Object.prototype.toString.call(bytes) !== "[object Uint8Array]") {
        throw new TypeError("ZIP entry bytes must be a Uint8Array.");
      }
      const key = pathKey(path);
      const name = encoder.encode(path);
      if (name.length > 0xffff) throw new RangeError("ZIP entry name is too long.");
      const size = bytes.byteLength;
      localBytes += localHeaderBytes + name.length + size;
      directoryBytes += directoryHeaderBytes + name.length;
      if (localBytes + directoryBytes + endRecordBytes > maximumBytes) {
        throw new RangeError("ZIP archive exceeds 30 MiB.");
      }
      records.push({ key, name, bytes, size });
    }

    const keys = records.map((entry) => entry.key).sort();
    for (let index = 1; index < keys.length; index++) {
      const previous = keys[index - 1];
      if (keys[index] === previous || keys[index].startsWith(previous + "\0")) {
        throw new TypeError("Duplicate or conflicting ZIP entry path.");
      }
    }

    const archive = new Uint8Array(localBytes + directoryBytes + endRecordBytes);
    const header = new DataView(archive.buffer);
    let local = 0;
    let directory = localBytes;
    for (const { name, bytes, size } of records) {
      if (bytes.byteLength !== size) throw new TypeError("ZIP entry bytes changed during export.");
      const dataOffset = local + localHeaderBytes + name.length;
      archive.set(name, local + localHeaderBytes);
      archive.set(bytes, dataOffset);
      const crc = crc32(archive.subarray(dataOffset, dataOffset + size));

      header.setUint32(local, 0x04034b50, true);
      header.setUint16(local + 4, 20, true);
      header.setUint16(local + 6, nameIsUTF8, true);
      header.setUint16(local + 12, dosDate, true);
      header.setUint32(local + 14, crc, true);
      header.setUint32(local + 18, size, true);
      header.setUint32(local + 22, size, true);
      header.setUint16(local + 26, name.length, true);

      header.setUint32(directory, 0x02014b50, true);
      header.setUint16(directory + 4, 20, true);
      header.setUint16(directory + 6, 20, true);
      header.setUint16(directory + 8, nameIsUTF8, true);
      header.setUint16(directory + 14, dosDate, true);
      header.setUint32(directory + 16, crc, true);
      header.setUint32(directory + 20, size, true);
      header.setUint32(directory + 24, size, true);
      header.setUint16(directory + 28, name.length, true);
      header.setUint32(directory + 42, local, true);
      archive.set(name, directory + directoryHeaderBytes);

      local = dataOffset + size;
      directory += directoryHeaderBytes + name.length;
    }

    header.setUint32(directory, 0x06054b50, true);
    header.setUint16(directory + 8, records.length, true);
    header.setUint16(directory + 10, records.length, true);
    header.setUint32(directory + 12, directoryBytes, true);
    header.setUint32(directory + 16, localBytes, true);
    return new Blob([archive], { type: "application/zip" });
  }

  globalThis.QuickZip = { build };
}());
