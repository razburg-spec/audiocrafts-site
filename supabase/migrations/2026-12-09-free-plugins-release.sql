-- 2026-12-09: free plugins release (Chroma 0.1.13, Prism 1.1.4, Lumen 0.5.8).
-- Run once in the Supabase SQL editor so My plugins shows the new versions (old file paths also redirect to these).
update public.downloads set version = '0.1.13', public_url = '/files/chroma/Chroma-0.1.13-mac.pkg', size_bytes = 9632498 where product_slug = 'chroma' and platform = 'mac';
update public.downloads set version = '0.1.13', public_url = '/files/chroma/Chroma-0.1.13-Windows-Setup.exe', size_bytes = 4690412 where product_slug = 'chroma' and platform = 'windows';
update public.downloads set version = '1.1.4', public_url = '/files/prism/Prism-1.1.4-mac.pkg', size_bytes = 9931250 where product_slug = 'prism' and platform = 'mac';
update public.downloads set version = '1.1.4', public_url = '/files/prism/Prism-1.1.4-Windows-Setup.exe', size_bytes = 4737172 where product_slug = 'prism' and platform = 'windows';
update public.downloads set version = '0.5.8', public_url = '/files/lumen/Lumen-0.5.8-mac.pkg', size_bytes = 10144985 where product_slug = 'lumen' and platform = 'mac';
update public.downloads set version = '0.5.8', public_url = '/files/lumen/Lumen-0.5.8-Windows-Setup.exe', size_bytes = 4756849 where product_slug = 'lumen' and platform = 'windows';
