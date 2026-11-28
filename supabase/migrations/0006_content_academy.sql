-- ============================================================================
-- Migration 0006: Short Videos, Creator Ecosystem & Academy / Patterns Domain
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.creator_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL UNIQUE REFERENCES public.profiles(id) ON DELETE CASCADE,
  handle text NOT NULL UNIQUE CHECK (handle ~ '^[a-z0-9_]{3,32}$'),
  display_name text NOT NULL,
  bio text,
  specialties text[] NOT NULL DEFAULT '{}'::text[],
  verification_status text NOT NULL DEFAULT 'draft' CHECK (verification_status IN ('draft', 'submitted', 'under_review', 'approved', 'rejected', 'suspended', 'reverification_required')),
  follower_count integer NOT NULL DEFAULT 0 CHECK (follower_count >= 0),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_creator_profiles_updated_at
  BEFORE UPDATE ON public.creator_profiles
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.videos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  category text NOT NULL CHECK (category IN ('stitching_tutorial', 'cutting_tutorial', 'fashion_design', 'sewing_technique', 'machine_maintenance', 'vendor_showcase', 'product_demo', 'embroidery', 'business_tips')),
  title text NOT NULL,
  caption text,
  language text NOT NULL DEFAULT 'en' CHECK (language IN ('en', 'kn', 'te', 'hi')),
  duration_seconds integer CHECK (duration_seconds IS NULL OR duration_seconds > 0),
  processing_status text NOT NULL DEFAULT 'uploading' CHECK (processing_status IN ('uploading', 'processing', 'ready', 'failed')),
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('pending', 'published', 'flagged', 'removed')),
  like_count integer NOT NULL DEFAULT 0 CHECK (like_count >= 0),
  save_count integer NOT NULL DEFAULT 0 CHECK (save_count >= 0),
  comment_count integer NOT NULL DEFAULT 0 CHECK (comment_count >= 0),
  view_count bigint NOT NULL DEFAULT 0 CHECK (view_count >= 0),
  related_template_id uuid REFERENCES public.pattern_templates(id) ON DELETE SET NULL,
  published_at timestamptz,
  deleted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_videos_feed ON public.videos(moderation_status, processing_status, published_at DESC, id DESC) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_videos_updated_at
  BEFORE UPDATE ON public.videos
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.video_media (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  video_id uuid NOT NULL UNIQUE REFERENCES public.videos(id) ON DELETE CASCADE,
  source_storage_path text NOT NULL,
  playback_hls_url text,
  playback_mp4_url text,
  thumbnail_url text,
  aspect_ratio numeric(5, 3) NOT NULL DEFAULT 0.562,
  provider_asset_id text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.video_likes (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (video_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.video_saves (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (video_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.video_comments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  parent_comment_id uuid REFERENCES public.video_comments(id) ON DELETE CASCADE,
  body text NOT NULL CHECK (char_length(trim(body)) BETWEEN 1 AND 1000),
  moderation_status text NOT NULL DEFAULT 'published' CHECK (moderation_status IN ('published', 'flagged', 'hidden')),
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_video_comments_video ON public.video_comments(video_id, created_at DESC) WHERE moderation_status = 'published';

CREATE TABLE IF NOT EXISTS public.creator_follows (
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE CASCADE,
  follower_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (creator_id, follower_user_id)
);

CREATE TABLE IF NOT EXISTS public.tagged_products (
  video_id uuid NOT NULL REFERENCES public.videos(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  timestamp_seconds integer CHECK (timestamp_seconds IS NULL OR timestamp_seconds >= 0),
  PRIMARY KEY (video_id, product_id)
);

CREATE TABLE IF NOT EXISTS public.content_reports (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  reporter_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  target_type text NOT NULL CHECK (target_type IN ('video', 'comment', 'product', 'review', 'creator', 'user')),
  target_id uuid NOT NULL,
  reason_code text NOT NULL,
  details text,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'under_review', 'action_taken', 'dismissed')),
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.courses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  title text NOT NULL,
  description text NOT NULL,
  level text NOT NULL CHECK (level IN ('beginner', 'intermediate', 'masterclass')),
  language text NOT NULL DEFAULT 'en' CHECK (language IN ('en', 'kn', 'te', 'hi')),
  is_free boolean NOT NULL DEFAULT false,
  price_minor bigint NOT NULL DEFAULT 0 CHECK (price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  store_product_id_ios text,
  store_product_id_android text,
  thumbnail_url text,
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('draft', 'pending', 'published', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_courses_updated_at
  BEFORE UPDATE ON public.courses
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.course_modules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  title text NOT NULL,
  sort_order integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.course_lessons (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  module_id uuid NOT NULL REFERENCES public.course_modules(id) ON DELETE CASCADE,
  title text NOT NULL,
  lesson_type text NOT NULL CHECK (lesson_type IN ('video', 'article', 'pattern_download', 'quiz')),
  duration_seconds integer,
  storage_path text,
  is_preview_free boolean NOT NULL DEFAULT false,
  sort_order integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.course_enrollments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  course_id uuid NOT NULL REFERENCES public.courses(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  enrolled_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  UNIQUE (course_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.lesson_progress (
  enrollment_id uuid NOT NULL REFERENCES public.course_enrollments(id) ON DELETE CASCADE,
  lesson_id uuid NOT NULL REFERENCES public.course_lessons(id) ON DELETE CASCADE,
  watched_seconds integer NOT NULL DEFAULT 0 CHECK (watched_seconds >= 0),
  is_completed boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (enrollment_id, lesson_id)
);

CREATE TABLE IF NOT EXISTS public.pattern_licenses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  code text NOT NULL UNIQUE,
  name text NOT NULL,
  allows_commercial_garment_sales boolean NOT NULL DEFAULT true,
  allows_resale_of_pattern_file boolean NOT NULL DEFAULT false,
  terms_text text NOT NULL
);

CREATE TABLE IF NOT EXISTS public.marketplace_patterns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  creator_id uuid NOT NULL REFERENCES public.creator_profiles(id) ON DELETE RESTRICT,
  template_version_id uuid REFERENCES public.pattern_template_versions(id) ON DELETE SET NULL,
  license_id uuid NOT NULL REFERENCES public.pattern_licenses(id) ON DELETE RESTRICT,
  slug text NOT NULL UNIQUE,
  title text NOT NULL,
  description text NOT NULL,
  preview_image_url text NOT NULL,
  pattern_storage_path text NOT NULL,
  is_free boolean NOT NULL DEFAULT false,
  price_minor bigint NOT NULL DEFAULT 0 CHECK (price_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  store_product_id_ios text,
  store_product_id_android text,
  moderation_status text NOT NULL DEFAULT 'pending' CHECK (moderation_status IN ('draft', 'pending', 'published', 'archived')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER trg_marketplace_patterns_updated_at
  BEFORE UPDATE ON public.marketplace_patterns
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

CREATE TABLE IF NOT EXISTS public.pattern_purchases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  pattern_id uuid NOT NULL REFERENCES public.marketplace_patterns(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  price_paid_minor bigint NOT NULL CHECK (price_paid_minor >= 0),
  currency char(3) NOT NULL DEFAULT 'INR',
  billing_channel text NOT NULL CHECK (billing_channel IN ('free', 'apple_iap', 'google_play_billing', 'web_gateway')),
  purchased_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (pattern_id, user_id)
);

CREATE TABLE IF NOT EXISTS public.content_entitlements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  entitlement_type text NOT NULL CHECK (entitlement_type IN ('course', 'pattern', 'subscription_tier')),
  target_id uuid NOT NULL,
  source_channel text NOT NULL CHECK (source_channel IN ('free', 'apple_iap', 'google_play_billing', 'web_gateway', 'admin_grant')),
  external_transaction_id text,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'expired', 'revoked', 'refunded')),
  granted_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz,
  UNIQUE (user_id, entitlement_type, target_id)
);
