// Resonai Backend - Next.js Configuration
// Optimized for production deployment with privacy and security

/** @type {import('next').NextConfig} */
const nextConfig = {
  // =============================================================================
  // CORE CONFIGURATION
  // =============================================================================
  
  // The dev server writes no instructions for coding agents: this repository's rules for
  // agents are the AGENTS.md at its root. agentUpgrade: false also ends Next's own warnings that
  // the installed version has a security advisory, in the terminal and in its DevTools.
  agentRules: false,

  // Enable experimental features
  experimental: {
    // serverExternalPackages removed for Next.js 15 compatibility
    // Prisma client is now handled automatically
    agentUpgrade: false,
  },

  // Output configuration
  output: 'standalone',
  
  // Image optimization
  images: {
    domains: [],
    formats: ['image/webp', 'image/avif'],
  },

  // =============================================================================
  // SECURITY HEADERS
  // =============================================================================
  
  async headers() {
    return [
      {
        source: '/(.*)',
        headers: [
          // Security headers
          {
            key: 'X-Frame-Options',
            value: 'DENY',
          },
          {
            key: 'X-Content-Type-Options',
            value: 'nosniff',
          },
          {
            key: 'Referrer-Policy',
            value: 'strict-origin-when-cross-origin',
          },
          {
            key: 'Permissions-Policy',
            value: 'camera=(), microphone=(), geolocation=(), interest-cohort=()',
          },
          // Privacy headers
          {
            key: 'X-Privacy-Policy',
            value: 'local-first, consent-first, no-audio-upload',
          },
        ],
      },
      {
        source: '/api/(.*)',
        headers: [
          // API-specific headers
          {
            key: 'X-API-Version',
            value: '1.0.0',
          },
          {
            key: 'X-Privacy-Compliance',
            value: 'GDPR, CCPA',
          },
        ],
      },
    ];
  },

  // =============================================================================
  // CORS CONFIGURATION
  // =============================================================================
  
  async rewrites() {
    return [
      {
        source: '/health',
        destination: '/api/health',
      },
    ];
  },

  // =============================================================================
  // ENVIRONMENT VARIABLES
  // =============================================================================
  
  env: {
    // Make environment variables available to the client
    NEXT_PUBLIC_APP_VERSION: process.env.OTEL_SERVICE_VERSION || '1.0.0',
    NEXT_PUBLIC_ENVIRONMENT: process.env.OTEL_ENVIRONMENT || 'development',
  },

  // =============================================================================
  // BUILD OPTIMIZATION
  // =============================================================================
  
  // Compiler options
  compiler: {
    removeConsole: process.env.NODE_ENV === 'production',
  },

  // Webpack configuration
  webpack: (config, { isServer }) => {
    // Optimize for production
    if (!isServer) {
      config.resolve.fallback = {
        ...config.resolve.fallback,
        fs: false,
        net: false,
        tls: false,
        stream: false,
        crypto: false,
        util: false,
        url: false,
        assert: false,
        http: false,
        https: false,
        os: false,
        buffer: false,
        dgram: false,
      };
    }

    // Prevent bundling gRPC exporter in client builds to avoid 'stream' errors
    config.resolve.alias = {
      ...config.resolve.alias,
      '@opentelemetry/exporter-trace-otlp-grpc': false,
      '@opentelemetry/exporter-jaeger': false,
    };

    // Add custom webpack plugins
    config.module.rules.push({
      test: /\.svg$/,
      use: ['@svgr/webpack'],
    });

    return config;
  },

  // =============================================================================
  // PRIVACY & COMPLIANCE
  // =============================================================================
  
  // Note: telemetry is disabled by default in Next.js 14+

  // =============================================================================
  // DEVELOPMENT CONFIGURATION
  // =============================================================================
  
  // Development server configuration
  devIndicators: {
    position: 'bottom-right',
  },

  // =============================================================================
  // PRODUCTION OPTIMIZATIONS
  // =============================================================================
  
  // Enable compression
  compress: true,

  // Runtime configuration
  // Note: serverRuntimeConfig and publicRuntimeConfig removed in Next.js 15+
  // Use environment variables directly or server-only imports instead
};

module.exports = nextConfig;
