import axios, { AxiosInstance, AxiosRequestConfig } from "axios";

const MBA_API_URL = process.env.MBA_API_URL || "http://api:8000";
const MBA_TOKEN = process.env.MBA_TOKEN || "";

export interface Policy {
  id: number;
  name: string;
  description: string | null;
  read_only: boolean;
  restrictions: Record<string, Record<string, boolean>>;
  enabled: boolean;
}

class MBAClient {
  private client: AxiosInstance;
  private _policy: Policy | null = null;
  private _policyAt = 0;

  constructor() {
    this.client = axios.create({
      baseURL: MBA_API_URL,
      timeout: 30000,
      headers: {
        Authorization: `Bearer ${MBA_TOKEN}`,
        "Content-Type": "application/json",
      },
    });
  }

  async getPolicy(): Promise<Policy> {
    const now = Date.now();
    if (this._policy && now - this._policyAt < 60000) {
      return this._policy;
    }
    const { data } = await this.client.get("/mcp/policies/active");
    this._policy = data;
    this._policyAt = now;
    return data;
  }

  async get(path: string, config?: AxiosRequestConfig) {
    const { data } = await this.client.get(path, config);
    return data;
  }

  async post(path: string, body?: unknown, config?: AxiosRequestConfig) {
    const { data } = await this.client.post(path, body, config);
    return data;
  }

  async patch(path: string, body?: unknown, config?: AxiosRequestConfig) {
    const { data } = await this.client.patch(path, body, config);
    return data;
  }

  async del(path: string, config?: AxiosRequestConfig) {
    const { data } = await this.client.delete(path, config);
    return data;
  }
}

export const mba = new MBAClient();
