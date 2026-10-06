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
yarn supabase db push
```

### 5. Configure Authentication

Configure your sign-in providers in the Supabase Dashboard.
