import path from 'path';
import { fileURLToPath } from 'url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));

/** @type {import('next').NextConfig} */
const nextConfig = {
  // Prevent Next from inferring the monorepo root when multiple lockfiles exist.
  turbopack: {
    root: __dirname,
  },
};

export default nextConfig;



