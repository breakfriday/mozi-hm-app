// Protocol matches mozi-agent/shared/device-link.ts (DeviceLinkQrPayload v1).
export interface DeviceLinkQrConfig {
  app: string;
  v: number;
  host: string;
  port: number;
  path: string;
  secure: boolean;
  ws: string;
}

export function parseDeviceLinkQr(raw: string): DeviceLinkQrConfig {
  if (raw.length === 0 || raw.length > 4096) {
    throw new Error('二维码内容为空或过长');
  }
  let config: DeviceLinkQrConfig;
  try {
    config = JSON.parse(raw) as DeviceLinkQrConfig;
  } catch (_) {
    throw new Error('请扫描 Mozi 设备互联服务的二维码');
  }
  if (!config || config.app !== 'mozi-device-link' || config.v !== 1) {
    throw new Error('不是支持的 Device Link 二维码（需要 v1）');
  }
  if (typeof config.host !== 'string' || typeof config.port !== 'number' ||
    typeof config.path !== 'string' || typeof config.secure !== 'boolean' || typeof config.ws !== 'string') {
    throw new Error('二维码连接配置字段不完整');
  }
  let host = config.host.trim();
  if (host.includes(':') && !host.startsWith('[')) {
    host = `[${host}]`;
  }
  if (!/^(\[[0-9a-fA-F:]+\]|[a-zA-Z0-9]+([a-zA-Z0-9.-]*[a-zA-Z0-9])?)$/.test(host)) {
    throw new Error('二维码中的主机地址无效');
  }
  if (/^[0-9.]+$/.test(host) && (host.split('.').length !== 4 ||
    host.split('.').some((part: string) => part.length === 0 || Number(part) > 255))) {
    throw new Error('二维码中的 IPv4 地址无效');
  }
  if (!Number.isInteger(config.port) || config.port < 1 || config.port > 65535 ||
    !config.path.startsWith('/') || /[\s?#]/.test(config.path)) {
    throw new Error('二维码中的端口或路径无效');
  }
  const expectedWs = `${config.secure ? 'wss' : 'ws'}://${host}:${config.port}${config.path}`;
  if (config.ws !== expectedWs) {
    throw new Error('二维码中的连接地址与配置不一致');
  }
  config.host = host;
  return config;
}
