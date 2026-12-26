import { MongoClient, ServerApiVersion } from 'mongodb';

const options = {
  serverApi: {
    version: ServerApiVersion.v1,
    strict: true,
    deprecationErrors: true,
  },
  serverSelectionTimeoutMS: 5000,
};

let clientPromise: Promise<MongoClient> | undefined;

function getClientPromise(): Promise<MongoClient> {
  if (clientPromise) return clientPromise;

  const uri = process.env.MONGO_URI;
  if (!uri) {
    throw new Error('Invalid/Missing environment variable: "MONGO_URI"');
  }

  // Em dev o client fica no `global`, senao cada hot reload abre conexao nova.
  const dev = process.env.NODE_ENV === 'development';
  const globalWithMongo = global as typeof globalThis & {
    _mongoClientPromise?: Promise<MongoClient>;
  };
  const attempt =
    (dev && globalWithMongo._mongoClientPromise) || new MongoClient(uri, options).connect();
  if (dev) globalWithMongo._mongoClientPromise = attempt;
  clientPromise = attempt;

  // Conexao inicial que falhou NAO pode ficar memorizada: sem isto, um Mongo
  // fora no boot do container deixava o app (e o /api/health) quebrado ate
  // reiniciar, mesmo com o Mongo de volta. Descarta a tentativa e a proxima
  // chamada reconecta. Depois de conectado, quem reconecta e' o proprio driver.
  attempt.catch((err) => {
    console.error('MongoDB connection error:', err.message);
    if (clientPromise === attempt) clientPromise = undefined;
    if (globalWithMongo._mongoClientPromise === attempt) delete globalWithMongo._mongoClientPromise;
  });

  return attempt;
}

// Lazy proxy delays connection until runtime (avoids build-time errors).
const clientProxy = new Proxy({} as Promise<MongoClient>, {
  get(_target, prop) {
    const promise = getClientPromise();
    const value = Reflect.get(promise, prop);
    return typeof value === 'function' ? value.bind(promise) : value;
  },
});

export default clientProxy;
