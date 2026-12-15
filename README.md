# Mankai Supabase

Database schema and data sync for [Mankai](https://github.com/mankai-app/mankai).

## Setup Instructions

### 1. Install Dependencies

```sh
yarn install
```

### 2. Login to Supabase

```sh
yarn supabase login
```

### 3. Link Project

Use your Project Reference ID from the Supabase Dashboard:

```sh
yarn supabase link --project-ref YOUR_PROJECT_REF
```

### 4. Push Database Changes

```sh
yarn supabase db push --remote
```

### 5. Configure Authentication

Mankai supports OAuth sign-in only.

In the Supabase Dashboard:

1. Enable and configure your OAuth providers under **Authentication > Sign In / Providers**.
2. Under **Authentication > URL Configuration**, set **Site URL** to `mankai://login-callback`.
