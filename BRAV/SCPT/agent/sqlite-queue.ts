#!/usr/bin/env node

/**
 * SQLite Queue Manager - SQLite-based queue with offline isolation
 * 
 * This module provides a robust queue system using SQLite with WAL mode
 * for better concurrency and offline isolation capabilities.
 */

import Database from 'better-sqlite3';
import { promises as fs } from 'fs';
import path from 'path';
import crypto from 'crypto';

interface QueueJob {
  id: string;
  type: string;
  priority: number;
  payload: any;
  status: 'pending' | 'processing' | 'completed' | 'failed' | 'retrying';
  createdAt: string;
  startedAt?: string;
  completedAt?: string;
  attempts: number;
  maxAttempts: number;
  agentId?: string;
  metadata: any;
}

interface QueueConfig {
  dbPath: string;
  walMode: boolean;
  maxRetries: number;
  retryDelay: number;
  maxConcurrentJobs: number;
  offlineMode: boolean;
}

class SQLiteQueueManager {
  private db: Database.Database;
  private config: QueueConfig;
  private isOffline: boolean = false;
  private processingJobs: Set<string> = new Set();

  constructor(config: Partial<QueueConfig> = {}) {
    this.config = {
      dbPath: '.agent/queue.db',
      walMode: true,
      maxRetries: 3,
      retryDelay: 5000,
      maxConcurrentJobs: 5,
      offlineMode: false,
      ...config
    };

    this.db = new Database(this.config.dbPath);
    // The sqlite3 driver this file used before left foreign keys unenforced; better-sqlite3 enforces them by
    // default. Keep the old behaviour: cleanupOldJobs deletes jobs whose history rows stay behind.
    this.db.pragma('foreign_keys = OFF');
    this.initializeDatabase();
    this.setupOfflineDetection();
  }

  // `undefined` is written as NULL, as the sqlite3 driver did; made explicit here so it does not rest on the driver.
  private bind(params: unknown[]): unknown[] {
    return params.map(value => (value === undefined ? null : value));
  }

  private run(sql: string, params: unknown[] = []): Database.RunResult {
    return this.db.prepare(sql).run(...this.bind(params));
  }

  private all(sql: string, params: unknown[] = []): any[] {
    return this.db.prepare(sql).all(...this.bind(params));
  }

  private initializeDatabase(): void {
    const ensureColumn = (column: string, definition: string) => {
      try {
        this.db.exec(`ALTER TABLE jobs ADD COLUMN ${definition}`);
      } catch (err: any) {
        if (!/duplicate column name/i.test(err.message)) {
          console.warn(`Failed to ensure column ${column}: ${err.message}`);
        }
      }
    };

    // Enable WAL mode for better concurrency
    if (this.config.walMode) {
      try {
        this.db.pragma('journal_mode = WAL');
      } catch (err: any) {
        console.warn('Failed to enable WAL mode:', err.message);
      }
    }

    // Create jobs table
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS jobs (
        id TEXT PRIMARY KEY,
        type TEXT NOT NULL,
        priority INTEGER DEFAULT 0,
        payload TEXT NOT NULL,
        status TEXT DEFAULT 'pending',
        created_at TEXT NOT NULL,
        started_at TEXT,
        completed_at TEXT,
        attempts INTEGER DEFAULT 0,
        max_attempts INTEGER DEFAULT 3,
        agent_id TEXT,
        metadata TEXT DEFAULT '{}'
      )
    `);
    ensureColumn('agent_id', 'agent_id TEXT');
    ensureColumn('metadata', "metadata TEXT DEFAULT '{}'");
    this.db.exec(`CREATE INDEX IF NOT EXISTS idx_jobs_status_priority ON jobs (status, priority DESC)`);
    this.db.exec(`CREATE INDEX IF NOT EXISTS idx_jobs_created_at ON jobs (created_at)`);
    this.db.exec(`CREATE INDEX IF NOT EXISTS idx_jobs_agent_id ON jobs (agent_id)`);

    // Create job history table for audit trail
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS job_history (
        id TEXT PRIMARY KEY,
        job_id TEXT NOT NULL,
        status TEXT NOT NULL,
        timestamp TEXT NOT NULL,
        message TEXT,
        metadata TEXT DEFAULT '{}',
        FOREIGN KEY (job_id) REFERENCES jobs (id)
      )
    `);

    // Create queue metrics table
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS queue_metrics (
        id TEXT PRIMARY KEY,
        timestamp TEXT NOT NULL,
        pending_count INTEGER DEFAULT 0,
        processing_count INTEGER DEFAULT 0,
        completed_count INTEGER DEFAULT 0,
        failed_count INTEGER DEFAULT 0,
        avg_processing_time REAL DEFAULT 0,
        throughput_per_minute REAL DEFAULT 0
      )
    `);
  }

  private setupOfflineDetection(): void {
    // Check for offline mode file
    const offlineFile = '.agent/OFFLINE';
    
    const checkOffline = async () => {
      try {
        await fs.access(offlineFile);
        this.isOffline = true;
        console.log('📴 Queue operating in offline mode');
      } catch {
        this.isOffline = false;
      }
    };

    checkOffline();
    
    // Check every 30 seconds
    setInterval(checkOffline, 30000);
  }

  async enqueue(job: Omit<QueueJob, 'id' | 'status' | 'createdAt' | 'attempts'>): Promise<string> {
    const jobId = this.generateJobId();
    const now = new Date().toISOString();

    const fullJob: QueueJob = {
      id: jobId,
      status: 'pending',
      createdAt: now,
      attempts: 0,
      ...job
    };

    this.run(
      `INSERT INTO jobs (id, type, priority, payload, status, created_at, attempts, max_attempts, agent_id, metadata)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      [
        fullJob.id,
        fullJob.type,
        fullJob.priority,
        JSON.stringify(fullJob.payload),
        fullJob.status,
        fullJob.createdAt,
        fullJob.attempts,
        fullJob.maxAttempts,
        fullJob.agentId || null,
        JSON.stringify(fullJob.metadata)
      ]
    );
    return jobId;
  }

  async dequeue(agentId: string, maxJobs: number = 1): Promise<QueueJob[]> {
    // Get jobs that are not being processed and within concurrency limits
    const rows = this.all(
      `SELECT * FROM jobs
       WHERE status = 'pending'
       AND (agent_id IS NULL OR agent_id = ?)
       AND id NOT IN (SELECT id FROM jobs WHERE status = 'processing')
       ORDER BY priority DESC, created_at ASC
       LIMIT ?`,
      [agentId, maxJobs]
    );

    const jobs = rows.map(this.mapRowToJob);

    // Mark jobs as processing
    if (jobs.length > 0) {
      const jobIds = jobs.map(job => job.id);
      await this.markJobsAsProcessing(jobIds, agentId);
    }
    return jobs;
  }

  private async markJobsAsProcessing(jobIds: string[], agentId: string): Promise<void> {
    const placeholders = jobIds.map(() => '?').join(',');
    const now = new Date().toISOString();

    this.run(
      `UPDATE jobs
       SET status = 'processing', started_at = ?, agent_id = ?, attempts = attempts + 1
       WHERE id IN (${placeholders})`,
      [now, agentId, ...jobIds]
    );
  }

  async completeJob(jobId: string, result?: any): Promise<void> {
    return this.updateJobStatus(jobId, 'completed', result);
  }

  async failJob(jobId: string, error: string, shouldRetry: boolean = true): Promise<void> {
    const job = await this.getJob(jobId);
    
    if (!job) {
      throw new Error(`Job ${jobId} not found`);
    }

    if (shouldRetry && job.attempts < job.maxAttempts) {
      // Retry the job
      await this.updateJobStatus(jobId, 'retrying', { error, retryAt: Date.now() + this.config.retryDelay });
      
      // Schedule retry
      setTimeout(() => {
        try {
          this.run('UPDATE jobs SET status = ? WHERE id = ?', ['pending', jobId]);
        } catch (err) {
          console.error('Failed to reset job status:', err);
        }
      }, this.config.retryDelay);
    } else {
      // Mark as permanently failed
      await this.updateJobStatus(jobId, 'failed', { error, finalAttempt: true });
    }
  }

  private async updateJobStatus(jobId: string, status: string, metadata?: any): Promise<void> {
    const now = new Date().toISOString();
    const updates: any = { status };

    if (status === 'completed' || status === 'failed') {
      updates.completed_at = now;
    }

    let query = 'UPDATE jobs SET status = ?, completed_at = ?';
    let params: any[] = [status, updates.completed_at];

    if (metadata) {
      query += ', metadata = ?';
      params.push(JSON.stringify(metadata));
    }

    query += ' WHERE id = ?';
    params.push(jobId);

    this.run(query, params);
    // Log to history
    await this.logJobHistory(jobId, status, metadata?.error || 'Job completed');
  }

  private async logJobHistory(jobId: string, status: string, message: string): Promise<void> {
    const historyId = this.generateJobId();
    const now = new Date().toISOString();

    this.run(
      'INSERT INTO job_history (id, job_id, status, timestamp, message) VALUES (?, ?, ?, ?, ?)',
      [historyId, jobId, status, now, message]
    );
  }

  async getJob(jobId: string): Promise<QueueJob | null> {
    const row = this.all('SELECT * FROM jobs WHERE id = ?', [jobId])[0];
    return row ? this.mapRowToJob(row) : null;
  }

  async getQueueStats(): Promise<any> {
    const rows = this.all(
      `SELECT
         status,
         COUNT(*) as count,
         AVG(CASE WHEN completed_at IS NOT NULL
             THEN (julianday(completed_at) - julianday(started_at)) * 24 * 60 * 60 * 1000
             ELSE NULL END) as avg_processing_time_ms
       FROM jobs
       GROUP BY status`
    );
    const stats: any = {};
    rows.forEach((row: any) => {
      stats[row.status] = {
        count: row.count,
        avgProcessingTime: row.avg_processing_time_ms || 0
      };
    });
    return stats;
  }

  async getJobHistory(jobId: string): Promise<any[]> {
    return this.all('SELECT * FROM job_history WHERE job_id = ? ORDER BY timestamp ASC', [jobId]);
  }

  async cleanupOldJobs(olderThanDays: number = 7): Promise<number> {
    const cutoffDate = new Date();
    cutoffDate.setDate(cutoffDate.getDate() - olderThanDays);
    const cutoffISO = cutoffDate.toISOString();

    return this.run('DELETE FROM jobs WHERE completed_at IS NOT NULL AND completed_at < ?', [cutoffISO]).changes;
  }

  async exportQueueData(): Promise<any> {
    const jobs = this.all('SELECT * FROM jobs ORDER BY created_at DESC');
    const history = this.all('SELECT * FROM job_history ORDER BY timestamp DESC');

    return {
      jobs: jobs.map(this.mapRowToJob),
      history,
      exportedAt: new Date().toISOString()
    };
  }

  async importQueueData(data: any): Promise<void> {
    // One transaction, as before. A row that cannot be written now rolls the whole import back and rejects;
    // with the sqlite3 driver the error of a single row was dropped and the rest was committed.
    const importAll = this.db.transaction(() => {
      // Import jobs
      const jobStmt = this.db.prepare(`
        INSERT OR REPLACE INTO jobs
        (id, type, priority, payload, status, created_at, started_at, completed_at, attempts, max_attempts, agent_id, metadata)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      `);

      data.jobs.forEach((job: QueueJob) => {
        jobStmt.run(...this.bind([
          job.id,
          job.type,
          job.priority,
          JSON.stringify(job.payload),
          job.status,
          job.createdAt,
          job.startedAt || null,
          job.completedAt || null,
          job.attempts,
          job.maxAttempts,
          job.agentId || null,
          JSON.stringify(job.metadata)
        ]));
      });

      // Import history
      const historyStmt = this.db.prepare(`
        INSERT OR REPLACE INTO job_history
        (id, job_id, status, timestamp, message, metadata)
        VALUES (?, ?, ?, ?, ?, ?)
      `);

      data.history.forEach((entry: any) => {
        historyStmt.run(...this.bind([
          entry.id,
          entry.job_id,
          entry.status,
          entry.timestamp,
          entry.message,
          JSON.stringify(entry.metadata || {})
        ]));
      });
    });

    importAll();
  }

  private mapRowToJob(row: any): QueueJob {
    return {
      id: row.id,
      type: row.type,
      priority: row.priority,
      payload: JSON.parse(row.payload),
      status: row.status,
      createdAt: row.created_at,
      startedAt: row.started_at,
      completedAt: row.completed_at,
      attempts: row.attempts,
      maxAttempts: row.max_attempts,
      agentId: row.agent_id,
      metadata: JSON.parse(row.metadata || '{}')
    };
  }

  private generateJobId(): string {
    return `job-${Date.now()}-${crypto.randomBytes(8).toString('hex')}`;
  }

  async close(): Promise<void> {
    this.db.close();
  }

  // Offline isolation methods
  async enableOfflineMode(): Promise<void> {
    await fs.writeFile('.agent/OFFLINE', JSON.stringify({
      enabled: true,
      timestamp: new Date().toISOString(),
      reason: 'Manual offline mode activation'
    }));
    this.isOffline = true;
  }

  async disableOfflineMode(): Promise<void> {
    try {
      await fs.unlink('.agent/OFFLINE');
    } catch {
      // File might not exist
    }
    this.isOffline = false;
  }

  isOfflineMode(): boolean {
    return this.isOffline;
  }
}

// Main execution for testing
if (require.main === module) {
  const queue = new SQLiteQueueManager();
  
  // Test the queue
  async function testQueue() {
    try {
      // Enqueue a test job
      const jobId = await queue.enqueue({
        type: 'test',
        priority: 1,
        payload: { message: 'Hello World' },
        maxAttempts: 3,
        metadata: { test: true }
      });
      
      console.log('Enqueued job:', jobId);
      
      // Dequeue the job
      const jobs = await queue.dequeue('test-agent', 1);
      console.log('Dequeued jobs:', jobs);
      
      // Complete the job
      if (jobs.length > 0) {
        await queue.completeJob(jobs[0].id, { result: 'success' });
        console.log('Job completed');
      }
      
      // Get stats
      const stats = await queue.getQueueStats();
      console.log('Queue stats:', stats);
      
    } catch (error) {
      console.error('Test failed:', error);
    } finally {
      await queue.close();
    }
  }
  
  testQueue();
}

export { SQLiteQueueManager, QueueJob, QueueConfig };
