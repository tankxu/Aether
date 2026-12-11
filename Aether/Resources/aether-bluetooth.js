// Aether 网页蓝牙（page world，主框架，document start）。
// iOS 的 WKWebView 没有 Web Bluetooth：用原生 CoreBluetooth（WebBluetooth.swift）补上标准的 navigator.bluetooth，
// 让 Chrome 里能用的 BLE 网页（硬件调试工具、手环 SDK、ESP32 配网页）在 Aether 里也能用。
// 和 Chrome 一样：只在安全上下文（https、localhost）和小应用里提供；requestDevice 要用户点击触发，
// 弹出原生的设备选择列表，用户选中的设备才对这个网站开放，而且只能访问请求时声明过的服务。
(() => {
  if (navigator.bluetooth) return;
  if (!(window.isSecureContext || location.protocol === 'aether-app:')) return;
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.aetherBluetooth;
  if (!handler) return;

  const domError = (name, message) => new DOMException(message, name);
  const call = (type, params = {}) => handler.postMessage({ type, ...params }).catch((e) => {
    const text = typeof e === 'string' ? e : (e && e.message) || String(e);
    // 原生返回 “名字: 说明”，还原成对应的 DOMException
    const m = /^(\w+Error): ([\s\S]*)$/.exec(text);
    throw m ? domError(m[1], m[2]) : domError('NetworkError', text);
  });

  // ---- UUID ----
  const BASE = '-0000-1000-8000-00805f9b34fb';
  const NAMES = {
    service: {
      generic_access: 0x1800, generic_attribute: 0x1801, device_information: 0x180a, heart_rate: 0x180d,
      battery_service: 0x180f, human_interface_device: 0x1812, cycling_speed_and_cadence: 0x1816,
      running_speed_and_cadence: 0x1814, environmental_sensing: 0x181a, body_composition: 0x181b,
      user_data: 0x181c, weight_scale: 0x181d, pulse_oximeter: 0x1822, fitness_machine: 0x1826,
      health_thermometer: 0x1809, blood_pressure: 0x1810, glucose: 0x1808, current_time: 0x1805, tx_power: 0x1804,
    },
    characteristic: {
      'gap.device_name': 0x2a00, 'gap.appearance': 0x2a01, battery_level: 0x2a19, heart_rate_measurement: 0x2a37,
      body_sensor_location: 0x2a38, heart_rate_control_point: 0x2a39, manufacturer_name_string: 0x2a29,
      model_number_string: 0x2a24, serial_number_string: 0x2a25, firmware_revision_string: 0x2a26,
      hardware_revision_string: 0x2a27, software_revision_string: 0x2a28, system_id: 0x2a23, temperature: 0x2a6e,
      humidity: 0x2a6f, temperature_measurement: 0x2a1c, plx_spot_check_measurement: 0x2a5e,
      plx_continuous_measurement: 0x2a5f, current_time: 0x2a2b,
    },
    descriptor: {
      'gatt.client_characteristic_configuration': 0x2902, 'gatt.characteristic_user_description': 0x2901,
    },
  };
  const canonicalUUID = (alias) => (alias >>> 0).toString(16).padStart(8, '0') + BASE;
  const resolve = (kind) => (name) => {
    if (typeof name === 'number') return canonicalUUID(name);
    if (typeof name !== 'string') throw new TypeError(`无效的 ${kind} UUID：${name}`);
    const s = name.toLowerCase();
    if (/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(s)) return s;
    if (/^(0x)?[0-9a-f]{4}$/.test(s) || /^0x[0-9a-f]{8}$/.test(s)) return canonicalUUID(parseInt(s.replace(/^0x/, ''), 16));
    if (NAMES[kind][s] !== undefined) return canonicalUUID(NAMES[kind][s]);
    throw new TypeError(`无效的 ${kind} 名字：'${name}'。用 128 位 UUID、16 位短号（如 0xfff0），或标准名字（如 'heart_rate'）`);
  };
  const BluetoothUUID = {
    canonicalUUID,
    getService: resolve('service'),
    getCharacteristic: resolve('characteristic'),
    getDescriptor: resolve('descriptor'),
  };

  // ---- 字节 ----
  const toBase64 = (source) => {
    let bytes;
    if (source instanceof ArrayBuffer) bytes = new Uint8Array(source);
    else if (ArrayBuffer.isView(source)) bytes = new Uint8Array(source.buffer, source.byteOffset, source.byteLength);
    else throw new TypeError('value 要是 ArrayBuffer、TypedArray 或 DataView');
    let s = '';
    for (let i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
    return btoa(s);
  };
  const toDataView = (b64) => {
    const s = atob(b64 || '');
    const bytes = new Uint8Array(s.length);
    for (let i = 0; i < s.length; i++) bytes[i] = s.charCodeAt(i);
    return new DataView(bytes.buffer);
  };

  // on<事件> 属性：和标准一样，既能 addEventListener，也能直接赋 onxxx
  const handlerProperty = (proto, type) => {
    const key = Symbol(type);
    Object.defineProperty(proto, `on${type}`, {
      get() { return this[key] ?? null; },
      set(fn) {
        if (this[key]) this.removeEventListener(type, this[key]);
        this[key] = typeof fn === 'function' ? fn : null;
        if (this[key]) this.addEventListener(type, this[key]);
      },
    });
  };

  // ---- 对象 ----
  const devices = new Map();          // id → BluetoothDevice
  const characteristics = new Map();  // 句柄 → BluetoothRemoteGATTCharacteristic

  class BluetoothDevice extends EventTarget {
    #gatt;
    constructor(info) {
      super();
      this.id = info.id;
      this.name = info.name ?? undefined;
      this.#gatt = new BluetoothRemoteGATTServer(this);
    }
    get gatt() { return this.#gatt; }
    get watchingAdvertisements() { return false; }
    async watchAdvertisements() { throw domError('NotSupportedError', 'Aether 暂不支持 watchAdvertisements'); }
    async forget() {
      await call('forget', { device: this.id });
      this.#gatt.connected = false;
      devices.delete(this.id);
    }
  }
  handlerProperty(BluetoothDevice.prototype, 'gattserverdisconnected');
  handlerProperty(BluetoothDevice.prototype, 'advertisementreceived');

  class BluetoothRemoteGATTServer {
    constructor(device) { this.device = device; this.connected = false; }
    async connect() {
      await call('connect', { device: this.device.id });
      this.connected = true;
      return this;
    }
    disconnect() {
      if (!this.connected) return;
      call('disconnect', { device: this.device.id }).catch(() => {});
      lost(this.device.id);
    }
    #need() { if (!this.connected) throw domError('NetworkError', 'GATT 服务器没有连接，先调用 device.gatt.connect()'); }
    async getPrimaryService(service) {
      this.#need();
      const list = await call('services', { device: this.device.id, uuid: BluetoothUUID.getService(service), single: true });
      return new BluetoothRemoteGATTService(this.device, list[0]);
    }
    async getPrimaryServices(service) {
      this.#need();
      const uuid = service === undefined ? null : BluetoothUUID.getService(service);
      const list = await call('services', { device: this.device.id, uuid });
      return list.map((s) => new BluetoothRemoteGATTService(this.device, s));
    }
  }

  class BluetoothRemoteGATTService extends EventTarget {
    #handle;
    constructor(device, info) {
      super();
      this.device = device;
      this.uuid = info.uuid;
      this.isPrimary = true;
      this.#handle = info.handle;
    }
    async getCharacteristic(characteristic) {
      const list = await call('characteristics', { device: this.device.id, service: this.#handle, uuid: BluetoothUUID.getCharacteristic(characteristic), single: true });
      return wrapCharacteristic(this, list[0]);
    }
    async getCharacteristics(characteristic) {
      const uuid = characteristic === undefined ? null : BluetoothUUID.getCharacteristic(characteristic);
      const list = await call('characteristics', { device: this.device.id, service: this.#handle, uuid });
      return list.map((c) => wrapCharacteristic(this, c));
    }
    async getIncludedService() { throw domError('NotSupportedError', 'Aether 暂不支持包含服务'); }
    async getIncludedServices() { return []; }
  }

  class BluetoothCharacteristicProperties {
    constructor(p) {
      for (const k of ['broadcast', 'read', 'writeWithoutResponse', 'write', 'notify', 'indicate',
        'authenticatedSignedWrites', 'reliableWrite', 'writableAuxiliaries']) this[k] = !!p[k];
    }
  }

  class BluetoothRemoteGATTCharacteristic extends EventTarget {
    #handle;
    constructor(service, info) {
      super();
      this.service = service;
      this.uuid = info.uuid;
      this.properties = new BluetoothCharacteristicProperties(info.properties || {});
      this.value = null;
      this.#handle = info.handle;
    }
    get _handle() { return this.#handle; }
    #args(extra) { return { device: this.service.device.id, characteristic: this.#handle, ...extra }; }
    async readValue() {
      const b64 = await call('read', this.#args());
      this.value = toDataView(b64);
      this.dispatchEvent(new Event('characteristicvaluechanged', { bubbles: true }));
      return this.value;
    }
    // writeValue 是旧名字：特征支持带回复写就用带回复，否则不带回复（和 Chrome 一样）
    writeValue(value) { return this.#write(value, this.properties.write ? 'response' : 'noResponse'); }
    writeValueWithResponse(value) { return this.#write(value, 'response'); }
    writeValueWithoutResponse(value) { return this.#write(value, 'noResponse'); }
    async #write(value, mode) {
      await call('write', this.#args({ value: toBase64(value), mode }));
    }
    async startNotifications() {
      await call('notify', this.#args({ on: true }));
      return this;
    }
    async stopNotifications() {
      await call('notify', this.#args({ on: false }));
      return this;
    }
    async getDescriptor() { throw domError('NotSupportedError', 'Aether 暂不支持描述符'); }
    async getDescriptors() { throw domError('NotSupportedError', 'Aether 暂不支持描述符'); }
  }
  handlerProperty(BluetoothRemoteGATTCharacteristic.prototype, 'characteristicvaluechanged');

  // 同一个特征多次 getCharacteristic 返回同一个对象，事件监听才不会丢
  function wrapCharacteristic(service, info) {
    let c = characteristics.get(info.handle);
    if (!c) {
      c = new BluetoothRemoteGATTCharacteristic(service, info);
      characteristics.set(info.handle, c);
    }
    return c;
  }

  function deviceFor(info) {
    let d = devices.get(info.id);
    if (!d) {
      d = new BluetoothDevice(info);
      devices.set(info.id, d);
    }
    return d;
  }

  function lost(id) {
    const d = devices.get(id);
    if (!d || !d.gatt.connected) return;
    d.gatt.connected = false;
    for (const [h, c] of characteristics) if (c.service.device === d) characteristics.delete(h);
    d.dispatchEvent(new Event('gattserverdisconnected', { bubbles: true }));
  }

  class Bluetooth extends EventTarget {
    async getAvailability() { return call('availability'); }
    async requestDevice(options = {}) {
      // 和 Chrome 一样必须由用户点击触发，免得网页一打开就弹选择框
      if (navigator.userActivation && !navigator.userActivation.isActive) {
        throw domError('SecurityError', '必须在用户点击等操作里调用 requestDevice()');
      }
      const { filters, acceptAllDevices = false, optionalServices = [], exclusionFilters } = options;
      if (acceptAllDevices === !!filters) {
        throw new TypeError('filters 和 acceptAllDevices: true 只能二选一');
      }
      const normFilter = (f) => {
        const out = {};
        if (f.services) out.services = f.services.map(BluetoothUUID.getService);
        if (f.name !== undefined) out.name = String(f.name);
        if (f.namePrefix !== undefined) {
          if (!f.namePrefix) throw new TypeError('namePrefix 不能是空字符串');
          out.namePrefix = String(f.namePrefix);
        }
        if (f.manufacturerData) out.manufacturerData = f.manufacturerData.map((m) => ({ companyIdentifier: m.companyIdentifier }));
        if (!Object.keys(out).length) throw new TypeError('filter 不能是空的');
        return out;
      };
      const info = await call('request', {
        filters: filters ? filters.map(normFilter) : null,
        exclusionFilters: exclusionFilters ? exclusionFilters.map(normFilter) : null,
        acceptAllDevices,
        optionalServices: optionalServices.map(BluetoothUUID.getService),
      });
      return deviceFor(info);
    }
    async getDevices() {
      return (await call('devices')).map(deviceFor);
    }
    get referringDevice() { return undefined; }
  }
  handlerProperty(Bluetooth.prototype, 'availabilitychanged');

  const bluetooth = new Bluetooth();
  Object.defineProperty(Navigator.prototype, 'bluetooth', { get: () => bluetooth, configurable: true, enumerable: true });
  for (const [name, value] of Object.entries({
    Bluetooth, BluetoothDevice, BluetoothRemoteGATTServer, BluetoothRemoteGATTService,
    BluetoothRemoteGATTCharacteristic, BluetoothCharacteristicProperties, BluetoothUUID,
  })) Object.defineProperty(window, name, { value, configurable: true, writable: true });

  // 原生送来的事件：通知（成批）、断开、可用性变化
  Object.defineProperty(window, '__aetherBluetoothEvent', {
    value: (events) => {
      for (const e of events) {
        if (e.type === 'value') {
          const c = characteristics.get(e.characteristic);
          if (!c) continue;
          c.value = toDataView(e.value);
          c.dispatchEvent(new Event('characteristicvaluechanged', { bubbles: true }));
        } else if (e.type === 'disconnected') {
          lost(e.device);
        } else if (e.type === 'availability') {
          const ev = new Event('availabilitychanged');
          ev.value = e.value;
          bluetooth.dispatchEvent(ev);
        }
      }
    },
  });

  // 离开页面时断开这个页面连着的设备（原生按页面计数，其他页面还在用就不断）
  window.addEventListener('pagehide', () => { handler.postMessage({ type: 'reset' }).catch(() => {}); });
  // 从往返缓存里恢复的页面：离开时连接已经放掉了
  window.addEventListener('pageshow', (e) => { if (e.persisted) for (const id of devices.keys()) lost(id); });
  handler.postMessage({ type: 'reset' }).catch(() => {});
})();
