# Bidness – Frontend

The frontend for **Bidness**, built with React and TypeScript as part of the Bidness monorepo.

## Tech Stack

- **React** – UI development
- **TypeScript** – Type safety
- **Vite** – Development server and build tooling
- **React Compiler** – React optimisation
- **Tailwind CSS** – Styling
- **React Router** – Client-side routing
- **Axios** – API communication
- **Oxlint** – Code linting
- **Prettier** – Code formatting

## Getting Started

### Prerequisites

- Node.js
- pnpm

### Install Dependencies

Run from the repository root:

```bash
pnpm install
```

### Start Development Server

```bash
pnpm --filter web-app dev
```

The frontend runs locally at `http://localhost:5173`.

### Production Build

```bash
pnpm --filter web-app build
```

### Preview Production Build

```bash
pnpm --filter web-app preview
```

## Development

The frontend is managed within the Bidness pnpm monorepo. Dependencies are managed using pnpm, with shared workspace configuration at the repository root.